//! Task's records of what Agent events bring to a Run: its text, tools,
//! outputs, file references and file changes. Moved from
//! runtime.zig unchanged; runtime.zig names each function as before.

const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const agent = @import("metawork_agent_contract");
const media_jobs = @import("media_jobs.zig");
const std = @import("std");
const task_policy = @import("product_task_policy");
const task_state = @import("product_task_state");
const CoreFileReference = runtime.CoreFileReference;
const EventContext = runtime.EventContext;
const ProjectedText = runtime.ProjectedText;
const growHistory = runtime.growHistory;
const redactTrackedTextSecrets = runtime.redactTrackedTextSecrets;
const takeActivityOrder = runtime.takeActivityOrder;
const takeRunOutputOrder = runtime.takeRunOutputOrder;
const toolRouteDigest = runtime.toolRouteDigest;
const replaceToolFileReferences = runtime.replaceToolFileReferences;

pub fn freeEventText(raw_context: *anyopaque, target: *task_state.TrackedText) void {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    context.effects.text.releaseBytes(target.list.capacity);
    target.list.deinit(context.runtime.allocator);
}

pub fn appendEventAssistant(
    raw_context: *anyopaque,
    target: *task_state.TrackedText,
    suffix: []const u8,
    max: usize,
    credential: []const u8,
) task_state.EventProjectionError!bool {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    if (suffix.len > max - target.list.items.len)
        return error.ProjectionCapacity;
    const needed = target.list.items.len + suffix.len;
    if (needed > target.list.capacity) {
        const growth = @max(@as(usize, 1024), target.list.capacity / 2);
        const desired = @min(max, @max(needed, target.list.capacity + growth));
        const added = desired - target.list.capacity;
        try context.effects.text.reserveBytes(added);
        target.list.ensureTotalCapacityPrecise(
            context.runtime.allocator,
            desired,
        ) catch |err| {
            context.effects.text.releaseBytes(added);
            return err;
        };
    }
    target.list.appendSliceAssumeCapacity(suffix);
    return redactTrackedTextSecrets(target, context.secrets(credential));
}

pub fn appendEventGroup(
    raw_context: *anyopaque,
    target: *task_state.TrackedText,
    first: []const u8,
    second: []const u8,
    max: usize,
    credential: []const u8,
) task_state.EventProjectionError!bool {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    const added = std.math.add(usize, first.len, second.len) catch
        return error.ProjectionCapacity;
    if (target.list.items.len > max or added > max - target.list.items.len)
        return error.ProjectionCapacity;
    const needed = target.list.items.len + added;
    if (needed > target.list.capacity) {
        const growth = @max(@as(usize, 1024), target.list.capacity / 2);
        const desired = @min(max, @max(needed, target.list.capacity + growth));
        const reserved = desired - target.list.capacity;
        try context.effects.text.reserveBytes(reserved);
        target.list.ensureTotalCapacityPrecise(
            context.runtime.allocator,
            desired,
        ) catch |err| {
            context.effects.text.releaseBytes(reserved);
            return err;
        };
    }
    // No fallible operation remains after the reserve, so callers may commit
    // their segment state immediately after this returns.
    target.list.appendSliceAssumeCapacity(first);
    target.list.appendSliceAssumeCapacity(second);
    return redactTrackedTextSecrets(target, context.secrets(credential));
}

pub fn replaceEventText(
    raw_context: *anyopaque,
    target: *[]u8,
    value: []const u8,
    max: usize,
    credential: []const u8,
) task_state.EventProjectionError!task_state.TextProjectionResult {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    const previous = target.*;
    const projected = try context.effects.text.project(
        value,
        max,
        context.secrets(credential),
        previous.len,
    );
    target.* = projected.value;
    context.effects.text.discardPrevious(previous);
    return .{ .truncated = projected.truncated, .redacted = projected.redacted };
}

pub fn findOrCreateEventTool(
    raw_context: *anyopaque,
    run_record: *task_state.RunRecord,
    id: []const u8,
    name: []const u8,
    input: []const u8,
) task_state.EventProjectionError!*task_state.ToolView {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    const digest = toolRouteDigest(id);
    if (findToolByRouteDigest(run_record.tools, digest)) |tool| {
        takeMcpToolName(context, run_record, tool, name);
        return tool;
    }
    const slot = try reserveToolSlot(context.runtime.allocator, run_record);
    const order = run_record.next_activity_order;
    var product_id_storage: [task_state.tool_product_id_capacity]u8 = undefined;
    const product_id = std.fmt.bufPrint(
        &product_id_storage,
        "tool-{d}",
        .{order},
    ) catch unreachable;
    const owned_id = (try context.effects.text.project(
        product_id,
        task_state.tool_product_id_capacity,
        &.{},
        0,
    )).value;
    errdefer context.effects.text.discardCandidate(owned_id);
    const owned_name = try context.effects.text.project(
        name,
        context.effects.max_tool_field_bytes,
        run_record.redactionSecrets(),
        0,
    );
    errdefer context.effects.text.discardCandidate(owned_name.value);
    const owned_input = try context.effects.text.project(
        input,
        context.effects.max_tool_field_bytes,
        run_record.redactionSecrets(),
        0,
    );
    errdefer context.effects.text.discardCandidate(owned_input.value);
    const progress = (try context.effects.text.project(
        "",
        context.effects.max_tool_field_bytes,
        &.{},
        0,
    )).value;
    errdefer context.effects.text.discardCandidate(progress);
    const content = (try context.effects.text.project(
        "",
        context.effects.max_tool_field_bytes,
        &.{},
        0,
    )).value;
    errdefer context.effects.text.discardCandidate(content);
    // References arrive with the result and are allocated for their count.
    run_record.tools[slot] = .{
        .route_digest = digest,
        .id = owned_id,
        .order = takeActivityOrder(run_record),
        .name = owned_name.value,
        .input = owned_input.value,
        .progress = progress,
        .content = content,
        .state = .running,
        .input_truncated = owned_input.value.len < input.len,
        .redacted = owned_name.redacted or owned_input.redacted,
    };
    const tool = &run_record.tools[slot].?;
    takeMcpToolName(context, run_record, tool, name);
    return tool;
}

/// Moves the name the call's MCP server uses into its record. A record that
/// has a name, or that another tool's call already took under the same id,
/// stays as it is. A name the history has no room for, or would have to cut,
/// is left out and the record stands without it.
fn takeMcpToolName(context: *EventContext, run: *task_state.RunRecord, tool: *task_state.ToolView, alias: []const u8) void {
    const index = for (run.pending_mcp_tool_names.items, 0..) |*entry, i| {
        if (std.mem.eql(u8, &entry.route_digest, &tool.route_digest)) break i;
    } else return;
    var pending = run.pending_mcp_tool_names.swapRemove(index);
    if (tool.mcp_tool_name != null or !std.mem.eql(u8, tool.name, alias)) return;
    const name = context.effects.text.project(pending.value(), task_state.max_mcp_tool_name_bytes, run.redactionSecrets(), 0) catch return;
    if (name.truncated) return context.effects.text.discardCandidate(name.value);
    tool.mcp_tool_name = name.value;
    tool.redacted = tool.redacted or name.redacted or pending.redacted;
}

pub fn captureTrackedOutputs(allocator: std.mem.Allocator, task: *const task_state.Task) ![]task_state.TrackedOutput {
    var tracked: std.ArrayList(task_state.TrackedOutput) = .empty;
    errdefer {
        for (tracked.items) |output| allocator.free(output.locator);
        tracked.deinit(allocator);
    }
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (!task_policy.runProjected(task, run)) continue;
        for (run.outputs.items) |*output| {
            if (output.redacted or output.locator.len == 0 or task_policy.conversationOutput(task, output) != output) continue;
            const id = std.fmt.bytesToHex(output.id, .lower);
            const rename_settled = for (task.settled_missing_output_ids.items) |settled| {
                if (std.mem.eql(u8, &settled, &id)) break true;
            } else false;
            const locator = try allocator.dupe(u8, output.locator);
            errdefer allocator.free(locator);
            try tracked.append(allocator, .{ .id = id, .locator = locator, .rename_settled = rename_settled });
        }
    };
    return tracked.toOwnedSlice(allocator);
}

pub fn freeTrackedOutputs(allocator: std.mem.Allocator, tracked: []task_state.TrackedOutput) void {
    for (tracked) |output| allocator.free(output.locator);
    allocator.free(tracked);
}

pub fn admitEventOutput(
    raw_context: *anyopaque,
    task: *task_state.Task,
    run: *task_state.RunRecord,
    receipt: *const agent.OutputReceipt,
) task_state.EventProjectionError!void {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    return admitOutput(context, task, run, receipt);
}

/// The one way a file becomes an output of a Run, whether a model presented
/// it, a Host tool saved it or the user added it. A Run holds one record per
/// path: shown again, the path keeps its identity and takes the new facts and
/// the new place. An output takes the place the Run's reply has reached.
pub fn admitOutput(
    context: *EventContext,
    task: *task_state.Task,
    run: *task_state.RunRecord,
    receipt: *const agent.OutputReceipt,
) task_state.EventProjectionError!void {
    try recordOutput(context, task, run, receipt);
    media_jobs.delivered(context.runtime, run, receipt.pathView());
}

fn recordOutput(
    context: *EventContext,
    task: *task_state.Task,
    run: *task_state.RunRecord,
    receipt: *const agent.OutputReceipt,
) task_state.EventProjectionError!void {
    receipt.validate() catch return error.InvalidDeliveryReceipt;
    const digest: task_state.OutputRecord.Digest = .{ .size_bytes = receipt.size_bytes, .sha256 = receipt.sha256 };
    for (run.outputs.items) |*existing| {
        if (!std.mem.eql(u8, &existing.id, &receipt.id)) continue;
        // The same receipt again names no new showing; one identity never
        // names two different facts.
        if (existing.digest == null or !std.meta.eql(existing.digest.?, digest) or existing.kind != receipt.kind or
            (!existing.redacted and !std.mem.eql(u8, existing.locator, receipt.pathView())))
            return error.InvalidDeliveryReceipt;
        return;
    }
    // The path is projected text: it counts against the bounded projection
    // like a file change's path.
    const path = try context.effects.text.project(
        receipt.pathView(),
        agent.OutputReceipt.max_path_bytes,
        run.redactionSecrets(),
        0,
    );
    var owned = true;
    defer if (owned) context.effects.text.discardCandidate(path.value);
    const redacted = path.redacted or path.truncated;
    if (!redacted) for (run.outputs.items) |*existing| {
        if (existing.redacted or !std.mem.eql(u8, existing.locator, path.value)) continue;
        existing.anchor = try outputPlace(task, run);
        existing.kind = receipt.kind;
        existing.digest = digest;
        forgetSettledAt(task, path.value);
        return;
    };
    if (run.outputs.items.len >= agent.max_outputs_per_run) return error.ToolCapacity;
    try run.outputs.ensureUnusedCapacity(context.runtime.allocator, 1);
    const anchor = try outputPlace(task, run);
    run.outputs.appendAssumeCapacity(.{
        .id = receipt.id,
        .locator = path.value,
        .kind = receipt.kind,
        .anchor = anchor,
        .digest = digest,
        .redacted = redacted,
        .after_reply = run.event_stream_finalized and task_state.productTerminalFacts(run) != null,
    });
    owned = false;
    if (!redacted) forgetSettledAt(task, path.value);
}

/// Showing a new file at a previously absent path gives that old identity a
/// new content baseline. A later disappearance must be eligible for search.
fn forgetSettledAt(task: *task_state.Task, path: []const u8) void {
    for (task.durable.runs) |*slot| if (slot.*) |*run| for (run.outputs.items) |*output| {
        if (output.redacted or !std.mem.eql(u8, output.locator, path)) continue;
        const id = std.fmt.bytesToHex(output.id, .lower);
        if (task_state.settledMissingIndex(task.settled_missing_output_ids.items, id)) |index|
            _ = task.settled_missing_output_ids.swapRemove(index);
    };
}

/// A file the Run showed, as the worker read it again when the Run ended:
/// the record of its path takes those facts and keeps its place. A path the
/// Run holds no visible record of has nothing to update.
pub fn refreshOutput(run: *task_state.RunRecord, receipt: *const agent.OutputReceipt) task_state.EventProjectionError!bool {
    receipt.validate() catch return error.InvalidDeliveryReceipt;
    const digest: task_state.OutputRecord.Digest = .{ .size_bytes = receipt.size_bytes, .sha256 = receipt.sha256 };
    for (run.outputs.items) |*existing| {
        if (existing.redacted or !std.mem.eql(u8, existing.locator, receipt.pathView())) continue;
        if (existing.kind == receipt.kind and existing.digest != null and std.meta.eql(existing.digest.?, digest)) return false;
        existing.kind = receipt.kind;
        existing.digest = digest;
        return true;
    }
    return false;
}

/// Follows the outputs whose files were gone from their paths as the Run
/// ended. Every record of such a path, in whichever Run, names the place its
/// file is at now; an output of the Run that ended whose file is nowhere is
/// taken out of it. A new path there is no room for, or that holds a
/// credential, leaves its record as it was. An earlier Run's record keeps the
/// first name it is taken from, for the text of the replies before this one.
pub fn adoptMissingOutputs(context: *EventContext, task: *task_state.Task, run: *task_state.RunRecord, missing: []const task_state.MissingOutputs.Entry) bool {
    var changed = false;
    for (missing) |*entry| {
        if (entry.of != .earlier_runs and dropMissingOutput(context, run, entry)) changed = true;
        const now = entry.now orelse continue;
        for (task.durable.runs) |*slot| if (slot.*) |*owner| for (owner.outputs.items) |*output| {
            if (entry.of != .every_run and (owner == run) != (entry.of == .ended_run)) continue;
            if (output.redacted or !std.mem.eql(u8, output.locator, entry.path)) continue;
            const path = context.effects.text.project(now, agent.OutputReceipt.max_path_bytes, run.redactionSecrets(), 0) catch continue;
            if (path.redacted or path.truncated) {
                context.effects.text.discardCandidate(path.value);
                continue;
            }
            if (owner != run and output.renamed == null)
                output.renamed = .{ .from = output.locator, .run_id = run.id }
            else
                context.effects.text.discardCandidate(output.locator);
            output.locator = path.value;
            owner.noteProjectionChange();
            changed = true;
        };
    }
    // A Run that only updated an earlier output shows it as well.
    if (changed) for (task.durable.runs) |*slot| if (slot.*) |*owner| {
        if (owner.updated_outputs.len != 0) owner.noteProjectionChange();
    };
    return changed;
}

/// Takes the record of a missing file out of the Run that ended, when the
/// file is nowhere or the Run shows it at its new path too. Those two are one
/// output: the first of them keeps its identity and place, with what the
/// file at the new path is.
fn dropMissingOutput(context: *EventContext, run: *task_state.RunRecord, entry: *const task_state.MissingOutputs.Entry) bool {
    const outputs = run.outputs.items;
    const index = outputIndex(outputs, entry.path) orelse return false;
    const lost = outputs[index].locator;
    var dropped = index;
    if (entry.now) |now| {
        const again = outputIndex(outputs, now) orelse return false;
        const present = outputs[again];
        const first = &outputs[@min(index, again)];
        first.locator = present.locator;
        first.kind = present.kind;
        first.digest = present.digest;
        dropped = @max(index, again);
    }
    _ = run.outputs.orderedRemove(dropped);
    context.effects.text.discardCandidate(lost);
    return true;
}

fn outputIndex(outputs: []const task_state.OutputRecord, path: []const u8) ?usize {
    for (outputs, 0..) |*output, index|
        if (!output.redacted and std.mem.eql(u8, output.locator, path)) return index;
    return null;
}

/// Where the Run's reply has reached: after the output parts it has, in the
/// Task's presentation order. A receipt adopted after the Run ended, or a
/// file the user added, lands at the end of the reply this way too.
fn outputPlace(task: *task_state.Task, run: *task_state.RunRecord) error{ProjectionCapacity}!task_state.PresentationAnchor {
    return .{ .after_output_count = run.outputPartCount(), .presentation_order = try takeRunOutputOrder(task, run) };
}

pub fn replaceEventFileReferences(
    raw_context: *anyopaque,
    tool: *task_state.ToolView,
    envelope: *const agent.OwnedCoreEvent,
    credential: []const u8,
    task_id: u64,
    run_generation: u64,
) task_state.EventProjectionError!void {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    const event = switch (envelope.event.value) {
        .unknown => unreachable,
        .known => |known| known,
    };
    const result = switch (event) {
        .tool_result => |value| value,
        else => unreachable,
    };
    const refs = if (comptime @hasField(@TypeOf(result), "file_refs"))
        result.file_refs
    else
        null;
    // A generation tool's record names the file it saved, as an ordinary
    // reference: what makes it an output is its receipt, not this. Both have
    // one identity, which still tells whose file it is once it was renamed.
    if (agent.generationTool(result.name) and envelope.output_receipts.len != 0) {
        var saved: [1]CoreFileReference = undefined;
        const count = @min(saved.len, envelope.output_receipts.len);
        for (envelope.output_receipts[0..count], saved[0..count]) |*receipt, *reference|
            reference.* = .{ .locator = .{ .workspace_path = receipt.pathView() }, .title = "", .kind = "created" };
        const id = std.fmt.bytesToHex(envelope.output_receipts[0].id, .lower);
        return replaceToolFileReferences(context, tool, saved[0..count], &id, credential, task_id, run_generation);
    }
    return replaceToolFileReferences(context, tool, refs orelse &.{}, null, credential, task_id, run_generation);
}

pub fn clearEventFileReferences(context: *EventContext, tool: *task_state.ToolView) void {
    const refs = tool.file_refs orelse return;
    for (refs) |*entry| {
        if (entry.*) |*reference| {
            context.effects.text.discardCandidate(reference.id);
            context.effects.text.discardCandidate(reference.title);
            context.effects.text.discardCandidate(reference.display_path);
            context.effects.text.discardCandidate(reference.kind);
            context.effects.text.discardCandidate(reference.locator);
        }
        entry.* = null;
    }
}

pub fn recordEventFileChanges(
    raw_context: *anyopaque,
    run: *task_state.RunRecord,
    envelope: *const agent.OwnedCoreEvent,
    task_id: u64,
    workspace_root: []const u8,
) bool {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    const event = switch (envelope.event.value) {
        .unknown => unreachable,
        .known => |known| known,
    };
    const observation = switch (event) {
        .file_changes => |value| value,
        else => unreachable,
    };
    var changed = false;
    if (observation.overflow or observation.lost)
        changed = markFileChangesIncomplete(run) or changed;
    for (observation.changes, 0..) |change, index| {
        const status: task_state.FileChangeStatus = switch (change.status) {
            .applied => .applied,
            .partial => .partial,
            .no_change, .failed, .rejected => continue,
        };
        const kind: task_state.FileChangeKind = switch (change.kind) {
            .created => .created,
            .modified => .modified,
            .deleted => .deleted,
            .moved => .moved,
        };
        const route_digest = fileChangeRouteDigest(observation.id, index);
        if (findFileChangeByRouteDigest(run.file_changes, route_digest) != null)
            continue;
        const slot = findEmptyFileChange(run.file_changes) orelse {
            changed = markFileChangesIncomplete(run) or changed;
            break;
        };
        var path_storage: [4096]u8 = undefined;
        const display_path = normalizedFileChangePath(
            change.locator,
            workspace_root,
            &path_storage,
        ) orelse {
            changed = markFileChangesIncomplete(run) or changed;
            continue;
        };
        var from_storage: [4096]u8 = undefined;
        const from_display_path = if (kind == .moved) blk: {
            const from = change.from_locator orelse {
                changed = markFileChangesIncomplete(run) or changed;
                continue;
            };
            break :blk normalizedFileChangePath(
                from,
                workspace_root,
                &from_storage,
            ) orelse {
                changed = markFileChangesIncomplete(run) or changed;
                continue;
            };
        } else null;
        const order = run.next_activity_order;
        var id_storage: [task_state.file_change_product_id_capacity]u8 = undefined;
        const product_id = std.fmt.bufPrint(
            &id_storage,
            "change-{d}-{d}-{d}",
            .{ task_id, run.generation, order },
        ) catch unreachable;
        var owned_id: ?[]u8 = null;
        var owned_path: ?[]u8 = null;
        var owned_from: ?[]u8 = null;
        const id_projection = context.effects.text.project(
            product_id,
            product_id.len,
            &.{},
            0,
        ) catch {
            changed = markFileChangesIncomplete(run) or changed;
            continue;
        };
        owned_id = id_projection.value;
        const path_projection = context.effects.text.project(
            display_path,
            context.effects.max_file_change_field_bytes,
            run.redactionSecrets(),
            0,
        ) catch {
            context.effects.text.discardCandidate(owned_id.?);
            changed = markFileChangesIncomplete(run) or changed;
            continue;
        };
        owned_path = path_projection.value;
        if (path_projection.truncated) {
            context.effects.text.discardCandidate(owned_path.?);
            context.effects.text.discardCandidate(owned_id.?);
            changed = markFileChangesIncomplete(run) or changed;
            continue;
        }
        var from_redacted = false;
        if (from_display_path) |from| {
            const from_projection = context.effects.text.project(
                from,
                context.effects.max_file_change_field_bytes,
                run.redactionSecrets(),
                0,
            ) catch {
                context.effects.text.discardCandidate(owned_path.?);
                context.effects.text.discardCandidate(owned_id.?);
                changed = markFileChangesIncomplete(run) or changed;
                continue;
            };
            owned_from = from_projection.value;
            if (from_projection.truncated) {
                context.effects.text.discardCandidate(owned_from.?);
                context.effects.text.discardCandidate(owned_path.?);
                context.effects.text.discardCandidate(owned_id.?);
                changed = markFileChangesIncomplete(run) or changed;
                continue;
            }
            from_redacted = from_projection.redacted;
        }
        run.file_changes[slot] = .{
            .route_digest = route_digest,
            .id = owned_id.?,
            .order = takeActivityOrder(run),
            .kind = kind,
            .status = status,
            .display_path = owned_path.?,
            .from_display_path = owned_from,
            .before_bytes = change.before_bytes,
            .after_bytes = change.after_bytes,
            .diff_complete = change.diff_complete,
            .redacted = path_projection.redacted or from_redacted,
        };
        std.debug.assert(run.file_changes[slot].?.order == order);
        if (change.unified_diff) |diff| if (diff.len != 0) {
            switch (context.effects.file_change_diff.enqueue(
                task_id,
                run.generation,
                order,
                diff,
            )) {
                .queued => |queued| {
                    run.pending_file_change_artifacts += 1;
                    run.file_changes[slot].?.redacted =
                        run.file_changes[slot].?.redacted or queued.redacted;
                },
                .unavailable => changed = markFileChangesIncomplete(run) or changed,
            }
        };
        changed = true;
    }
    return changed;
}

pub fn markFileChangesIncomplete(run: *task_state.RunRecord) bool {
    run.file_changes_known_loss = true;
    if (run.file_change_observation == .incomplete) return false;
    run.file_change_observation = .incomplete;
    return true;
}

pub fn fileChangeRouteDigest(
    event_id: []const u8,
    index: usize,
) [task_state.file_change_route_digest_bytes]u8 {
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    digest.update(event_id);
    digest.update(&.{0});
    var index_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &index_bytes, @intCast(index), .big);
    digest.update(&index_bytes);
    var result: [task_state.file_change_route_digest_bytes]u8 = undefined;
    digest.final(&result);
    return result;
}

pub fn findFileChangeByRouteDigest(
    changes: []?task_state.FileChangeView,
    digest: [task_state.file_change_route_digest_bytes]u8,
) ?*task_state.FileChangeView {
    for (changes) |*entry| if (entry.*) |*change|
        if (std.mem.eql(u8, &change.route_digest, &digest)) return change;
    return null;
}

pub fn findEmptyFileChange(changes: []?task_state.FileChangeView) ?usize {
    for (changes, 0..) |entry, index| if (entry == null) return index;
    return null;
}

pub fn normalizedFileChangePath(
    locator: anytype,
    workspace_root: []const u8,
    storage: []u8,
) ?[]const u8 {
    const source = switch (locator) {
        .workspace_path => |path| path,
        .absolute_path => |absolute| absoluteInsideWorkspace(
            workspace_root,
            absolute,
        ) orelse return null,
        .uri => return null,
    };
    if (source.len == 0 or source.len > storage.len or std.fs.path.isAbsolute(source))
        return null;
    var written: usize = 0;
    var component_start: usize = 0;
    var index: usize = 0;
    while (index <= source.len) : (index += 1) {
        if (index != source.len and source[index] != '/' and source[index] != '\\')
            continue;
        const component = source[component_start..index];
        if (component.len == 0 or std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, "..") or
            std.mem.indexOfScalar(u8, component, 0) != null or
            (@import("builtin").os.tag == .windows and
                std.mem.indexOfScalar(u8, component, ':') != null))
            return null;
        if (written != 0) {
            if (written == storage.len) return null;
            storage[written] = '/';
            written += 1;
        }
        if (component.len > storage.len - written) return null;
        @memcpy(storage[written..][0..component.len], component);
        written += component.len;
        component_start = index + 1;
    }
    return storage[0..written];
}

pub fn absoluteInsideWorkspace(root: []const u8, absolute: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(absolute)) return null;
    var root_len = root.len;
    while (root_len > 1 and (root[root_len - 1] == '/' or root[root_len - 1] == '\\'))
        root_len -= 1;
    if (absolute.len <= root_len) return null;
    for (root[0..root_len], absolute[0..root_len]) |left, right| {
        const same_separator = (left == '/' or left == '\\') and
            (right == '/' or right == '\\');
        const same = if (@import("builtin").os.tag == .windows)
            std.ascii.toLower(left) == std.ascii.toLower(right)
        else
            left == right;
        if (!same and !same_separator) return null;
    }
    if (absolute[root_len] != '/' and absolute[root_len] != '\\') return null;
    return absolute[root_len + 1 ..];
}

pub fn findEmptyTool(entries: []?task_state.ToolView) ?usize {
    for (entries, 0..) |entry, index| if (entry == null) return index;
    return null;
}

/// A Run keeps every Tool record; the slots double when full. Growth moves
/// the records, which is safe because a `*ToolView` lives only inside one
/// main-thread event or receipt application: snapshots and Tool pages format
/// synchronously, file previews copy what they resolve, persistence copies
/// into its own wire array and no worker reads a Run's Tool slots.
pub fn reserveToolSlot(allocator: std.mem.Allocator, run: *task_state.RunRecord) std.mem.Allocator.Error!usize {
    return findEmptyTool(run.tools) orelse growHistory(allocator, task_state.ToolView, &run.tools);
}

pub fn findToolByRouteDigest(
    tools: []?task_state.ToolView,
    digest: [task_state.tool_route_digest_bytes]u8,
) ?*task_state.ToolView {
    for (tools) |*entry| if (entry.*) |*tool|
        if (std.mem.eql(u8, &tool.route_digest, &digest)) return tool;
    return null;
}

pub fn formatFileReferenceId(
    storage: []u8,
    task_id: u64,
    run_generation: u64,
    tool_order: u64,
    index: usize,
) []const u8 {
    return std.fmt.bufPrint(
        storage,
        "file-{d}-{d}-{d}-{d}",
        .{ task_id, run_generation, tool_order, index },
    ) catch unreachable;
}
