//! Stateless Product Workspace projection.
//! View borrows Registry facts plus callback-scoped Task signals and
//! credential-aware text writers. It owns no aggregate state or
//! external capability.

const std = @import("std");
const workspace = @import("product_workspace_runtime");

pub const Error = error{SnapshotTooLarge};

pub const Projection = struct {
    id: u64,
    epoch: u64,
    kind: workspace.Kind,
    canonical_root: []const u8,
    display_name: []const u8,
    authorization: workspace.Authorization,
    last_removal_failure: workspace.RemovalFailure,
    recent_order: u64,
    project_entry: bool = false,
    signals: workspace.Signals,
};

/// Callback-scoped projection mechanics retained by Product Control. View
/// never stores this provider or obtains Task, Skill, credential, or Control
/// identities from it.
pub const Provider = struct {
    context: *const anyopaque,
    signals_fn: *const fn (*const anyopaque, u64) workspace.Signals,
    contains_sensitive_fn: *const fn (*const anyopaque, []const u8) bool,
    write_json_fn: *const fn (*const anyopaque, *std.Io.Writer, []const u8) Error!void,

    fn signals(self: Provider, workspace_id: u64) workspace.Signals {
        return self.signals_fn(self.context, workspace_id);
    }

    fn containsSensitive(self: Provider, value: []const u8) bool {
        return self.contains_sensitive_fn(self.context, value);
    }

    fn writeJson(self: Provider, writer: *std.Io.Writer, value: []const u8) Error!void {
        return self.write_json_fn(self.context, writer, value);
    }
};

pub fn copyProjections(
    runtime: *const workspace.Runtime,
    output: []Projection,
    provider: Provider,
) error{WorkspaceCapacity}![]const Projection {
    var count: usize = 0;
    for (0..runtime.slotCount()) |index| {
        const fact = runtime.factsAt(index) orelse continue;
        if (fact.kind == .manual and !fact.visible) continue;
        if (count == output.len) return error.WorkspaceCapacity;
        output[count] = .{
            .id = fact.id,
            .epoch = fact.epoch,
            .kind = fact.kind,
            .canonical_root = fact.projected_root,
            .display_name = fact.display_name,
            .authorization = fact.authorization,
            .last_removal_failure = fact.last_removal_failure,
            .recent_order = fact.recent_order,
            .project_entry = fact.project_entry,
            .signals = provider.signals(fact.id),
        };
        count += 1;
    }
    std.mem.sort(
        Projection,
        output[0..count],
        {},
        struct {
            fn lessThan(_: void, left: Projection, right: Projection) bool {
                if (left.recent_order == right.recent_order) return left.id < right.id;
                return left.recent_order > right.recent_order;
            }
        }.lessThan,
    );
    return output[0..count];
}

pub fn writeProjectionList(
    writer: *std.Io.Writer,
    runtime: *const workspace.Runtime,
    provider: Provider,
) Error!void {
    return writeList(writer, runtime, provider);
}

/// Charge the encoded identity and projected text of each visible row plus room
/// for its mutable fields. Subsequent task or directory changes need no admission.
pub fn registrationBytes(runtime: *const workspace.Runtime) Error!usize {
    var buffer: [512]u8 = undefined;
    var counter = std.Io.Writer.Discarding.init(&buffer);
    try writeList(&counter.writer, runtime, null);
    return @intCast(counter.fullCount());
}

fn writeList(writer: *std.Io.Writer, runtime: *const workspace.Runtime, provider: ?Provider) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    var count: usize = 0;
    for (0..runtime.slotCount()) |index| {
        const fact = runtime.factsAt(index) orelse continue;
        if (fact.kind == .manual and !fact.visible) continue;
        if (count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        count += 1;
        try writeObject(writer, fact, provider);
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

fn writeObject(
    writer: *std.Io.Writer,
    current: workspace.Facts,
    provider: ?Provider,
) Error!void {
    var fact = current;
    var signals: workspace.Signals = undefined;
    var redacted = false;
    if (provider) |live| {
        signals = live.signals(fact.id);
        redacted = fact.projection_redacted or live.containsSensitive(fact.display_name) or live.containsSensitive(fact.projected_root);
    } else {
        fact.epoch = std.math.maxInt(u64);
        fact.recent_order = std.math.maxInt(u64);
        fact.project_entry = false; // Longer JSON boolean.
        fact.project_pinned = false;
        fact.authorization = comptime longestTag(workspace.Authorization);
        fact.last_removal_failure = comptime longestTag(workspace.RemovalFailure);
        signals = .{
            .running = std.math.maxInt(u32),
            .attention = std.math.maxInt(u32),
            .failed_or_interrupted = std.math.maxInt(u32),
        };
    }
    writer.print("{{\"id\":\"{d}\",\"epoch\":\"{d}\",\"kind\":\"{s}\",\"displayName\":", .{
        fact.id,
        fact.epoch,
        @tagName(fact.kind),
    }) catch return error.SnapshotTooLarge;
    try writeText(provider, writer, fact.display_name);
    writer.writeAll(",\"canonicalRoot\":") catch return error.SnapshotTooLarge;
    try writeText(provider, writer, fact.projected_root);
    writer.print(",\"projectEntry\":{},\"projectPinned\":{},\"redacted\":{},\"authorization\":\"{s}\",\"lastRemovalFailure\":", .{
        fact.project_entry,
        fact.project_pinned,
        redacted,
        @tagName(fact.authorization),
    }) catch return error.SnapshotTooLarge;
    if (fact.last_removal_failure == .none)
        writer.writeAll("null") catch return error.SnapshotTooLarge
    else
        writer.print("\"{s}\"", .{@tagName(fact.last_removal_failure)}) catch
            return error.SnapshotTooLarge;
    writer.print(",\"recentOrder\":\"{d}\",\"signals\":{{\"running\":{},\"attention\":{},\"failedOrInterrupted\":{}}}}}", .{
        fact.recent_order,
        signals.running,
        signals.attention,
        signals.failed_or_interrupted,
    }) catch return error.SnapshotTooLarge;
}

fn longestTag(comptime E: type) E {
    const tags = std.enums.values(E);
    var longest = tags[0];
    for (tags) |tag| if (@tagName(tag).len > @tagName(longest).len) {
        longest = tag;
    };
    return longest;
}

fn writeText(provider: ?Provider, writer: *std.Io.Writer, value: []const u8) Error!void {
    if (provider) |live| return live.writeJson(writer, value);
    // Credential masking only shortens the stored text and its JSON escapes.
    std.json.Stringify.encodeJsonString(value, .{}, writer) catch return error.SnapshotTooLarge;
}
