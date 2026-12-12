//! Task's records of what Agent events bring to a Run: its text, tools,
//! outputs, generated media, file references and file changes. Moved from
//! runtime.zig unchanged; runtime.zig names each function as before.

const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const agent = @import("metawork_agent_contract");
const std = @import("std");
const task_policy = @import("product_task_policy");
const task_state = @import("product_task_state");
const CoreFileReference = runtime.CoreFileReference;
const EventContext = runtime.EventContext;
const ProjectedText = runtime.ProjectedText;
const growHistory = runtime.growHistory;
const redactTrackedTextSecrets = runtime.redactTrackedTextSecrets;
const takeActivityOrder = runtime.takeActivityOrder;
const takeRunPresentationOrder = runtime.takeRunPresentationOrder;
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
    if (findToolByRouteDigest(run_record.tools, digest)) |tool| return tool;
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
    return &run_record.tools[slot].?;
}

pub fn captureTrackedOutputs(allocator: std.mem.Allocator, task: *const task_state.Task) ![]task_state.TrackedOutput {
    var tracked: std.ArrayList(task_state.TrackedOutput) = .empty;
    errdefer {
        for (tracked.items) |output| allocator.free(output.locator);
        tracked.deinit(allocator);
    }
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (!task_policy.runProjected(task, run)) continue;
        for (&run.outputs) |*slot| if (slot.*) |*output| {
            if (output.redacted or output.locator.len == 0 or task_policy.conversationOutput(task, output) != output) continue;
            const locator = try allocator.dupe(u8, output.locator);
            errdefer allocator.free(locator);
            try tracked.append(allocator, .{ .id = std.fmt.bytesToHex(output.id, .lower), .locator = locator });
        };
    };
    return tracked.toOwnedSlice(allocator);
}

pub fn freeTrackedOutputs(allocator: std.mem.Allocator, tracked: []task_state.TrackedOutput) void {
    for (tracked) |output| allocator.free(output.locator);
    allocator.free(tracked);
}

pub fn recordEventOutput(
    raw_context: *anyopaque,
    run: *task_state.RunRecord,
    receipt: *const agent.FileDeliveryReceipt,
) task_state.EventProjectionError!void {
    receipt.validate() catch return error.InvalidDeliveryReceipt;
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    var empty: ?*?task_state.OutputRecord = null;
    for (&run.outputs) |*entry| {
        if (entry.*) |*existing| {
            if (!std.mem.eql(u8, &existing.id, &receipt.id)) continue;
            if (existing.size_bytes != receipt.size_bytes or
                !std.mem.eql(u8, &existing.sha256, &receipt.sha256) or
                (!existing.redacted and !std.mem.eql(u8, existing.locator, receipt.pathView())))
                return error.InvalidDeliveryReceipt;
            return;
        } else if (empty == null) empty = entry;
    }
    const slot = empty orelse return error.ToolCapacity;
    const path = try context.effects.text.projectReceipt(
        receipt.pathView(),
        agent.FileDeliveryReceipt.max_path_bytes,
        run.redactionSecrets(),
    );
    slot.* = .{
        .id = receipt.id,
        .locator = path.value,
        .size_bytes = receipt.size_bytes,
        .sha256 = receipt.sha256,
        .redacted = path.redacted or path.truncated,
    };
}

pub fn retainEventGeneratedMedia(raw_context: *anyopaque, run: *task_state.RunRecord, id: []const u8, path: []const u8, task_id: u64, media: task_state.GeneratedMedia) task_state.EventProjectionError!*task_state.ToolView {
    const context: *EventContext = @ptrCast(@alignCast(raw_context));
    return retainGeneratedMedia(context, run, toolRouteDigest(id), path, task_id, media);
}

pub fn retainGeneratedMedia(context: *EventContext, run: *task_state.RunRecord, digest: [agent.tool_route_digest_bytes]u8, path: []const u8, task_id: u64, media: task_state.GeneratedMedia) task_state.EventProjectionError!*task_state.ToolView {
    const generated = [_]CoreFileReference{.{ .locator = .{ .workspace_path = path }, .title = "", .kind = @tagName(media) }};
    // Terminal receipt tails reach this outside an event. The revision moves
    // only once a record carries the references; a failure changes none.
    if (findToolByRouteDigest(run.tools, digest)) |tool| {
        try replaceToolFileReferences(context, tool, &generated, media, run.initial_credentials[0], task_id, run.generation);
        run.tool_revision +%= 1;
        if (!tool.receipt_metadata) {
            // Existing owned identity moves from display accounting to the
            // already bounded trusted metadata owner, without copying it.
            context.effects.text.releaseBytes(tool.id.len + tool.name.len);
            tool.receipt_metadata = true;
        }
        return tool;
    }
    const slot = try reserveToolSlot(context.runtime.allocator, run);
    var storage: [task_state.tool_product_id_capacity]u8 = undefined;
    const id = std.fmt.bufPrint(&storage, "tool-{d}", .{run.next_activity_order}) catch unreachable;
    const owned_id = try context.effects.text.projectReceipt(id, storage.len, &.{});
    errdefer context.runtime.allocator.free(owned_id.value);
    const name = try context.effects.text.projectReceipt(if (media == .image) "GenerateImage" else "GenerateVideo", context.effects.max_tool_field_bytes, run.redactionSecrets());
    errdefer context.runtime.allocator.free(name.value);
    var candidate = task_state.ToolView{
        .route_digest = digest,
        .id = owned_id.value,
        .name = name.value,
        .order = takeActivityOrder(run),
        .input = &.{},
        .progress = &.{},
        .content = &.{},
        .state = .completed,
        .receipt_metadata = true,
        .redacted = name.redacted,
    };
    errdefer {
        clearEventFileReferences(context, &candidate);
        if (candidate.file_refs) |refs| context.runtime.allocator.free(refs);
    }
    try replaceToolFileReferences(context, &candidate, &generated, media, run.initial_credentials[0], task_id, run.generation);
    run.tool_revision +%= 1;
    run.tools[slot] = candidate;
    return &run.tools[slot].?;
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
    const generated = [_]CoreFileReference{.{ .locator = .{ .workspace_path = envelope.generated_image_path orelse "" }, .title = "", .kind = "image" }};
    const values = if (envelope.generated_image_path != null) &generated else refs orelse &.{};
    return replaceToolFileReferences(context, tool, values, if (envelope.generated_image_path != null) .image else null, credential, task_id, run_generation);
}

pub fn projectReferenceText(context: *EventContext, receipt: bool, value: []const u8, max: usize, sensitive: []const []const u8, reclaimable: usize) task_state.EventProjectionError!ProjectedText {
    if (receipt) return context.effects.text.projectReceipt(value, max, sensitive);
    return context.effects.text.project(value, max, sensitive, reclaimable);
}

pub fn discardReferenceText(context: *EventContext, receipt: bool, value: []u8) void {
    if (receipt) context.runtime.allocator.free(value) else context.effects.text.discardCandidate(value);
}

pub fn clearEventFileReferences(context: *EventContext, tool: *task_state.ToolView) void {
    const refs = tool.file_refs orelse return;
    for (refs) |*entry| {
        if (entry.*) |*reference| {
            discardReferenceText(context, reference.generated(), reference.id);
            discardReferenceText(context, reference.generated(), reference.title);
            discardReferenceText(context, reference.generated(), reference.display_path);
            discardReferenceText(context, reference.generated(), reference.kind);
            discardReferenceText(context, reference.generated(), reference.locator);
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
