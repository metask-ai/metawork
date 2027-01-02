//! Pure Product Control-owned Product Task snapshot derivation.
//! This module borrows Task state plus callback-scoped text, catalog, and
//! pending-UI projectors. It owns no allocator, credential, Session, worker,
//! durable effect, revision, or root snapshot orchestration.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const product_skill = @import("metawork_product_skill");
const task_state = @import("product_task_state");
const permission_decision = @import("product_permission_decision");
const task_policy = @import("product_task_policy");
const terminal_rules = @import("product_task_terminal");
const task_recovery = @import("product_task_recovery");
const view_contract = @import("product_task_view_contract");
const product_instructions = @import("metawork_product_instructions").source;

pub const Error = std.mem.Allocator.Error || error{
    SnapshotTooLarge,
    InvalidUiResponse,
};

const max_permission_presentation_input_bytes: usize = 128 * 1024;
pub const max_permission_presentation_bytes: usize = 4 * 1024;

// Borrowed parser scratch with the same FixedBufferAllocator behavior. Keep
// the high-water mark across free, shrink and reset so every formerly owned
// byte is scrubbed, without touching the unused part of each 128 KiB buffer.
const JsonScratch = struct {
    fixed: std.heap.FixedBufferAllocator,
    used: usize = 0,

    fn init(bytes: []u8) JsonScratch {
        return .{ .fixed = .init(bytes) };
    }
    fn allocator(self: *JsonScratch) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn reset(self: *JsonScratch) void {
        self.fixed.reset();
    }
    fn clear(self: *JsonScratch) void {
        std.crypto.secureZero(u8, self.fixed.buffer[0..self.used]);
        self.fixed.reset();
        self.used = 0;
    }
    fn alloc(context: *anyopaque, size: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *JsonScratch = @ptrCast(@alignCast(context));
        const result = std.heap.FixedBufferAllocator.alloc(&self.fixed, size, alignment, ra);
        self.used = @max(self.used, self.fixed.end_index);
        return result;
    }
    fn resize(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, size: usize, ra: usize) bool {
        const self: *JsonScratch = @ptrCast(@alignCast(context));
        const result = std.heap.FixedBufferAllocator.resize(&self.fixed, bytes, alignment, size, ra);
        self.used = @max(self.used, self.fixed.end_index);
        return result;
    }
    fn remap(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, size: usize, ra: usize) ?[*]u8 {
        return if (resize(context, bytes, alignment, size, ra)) bytes.ptr else null;
    }
    fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *JsonScratch = @ptrCast(@alignCast(context));
        std.heap.FixedBufferAllocator.free(&self.fixed, bytes, alignment, ra);
    }
};

test "Product view JSON scratch scrubs freed shrunk remapped reset and failed-parse allocations" {
    var bytes: [4096]u8 = @splat(0xa5);
    var scratch = JsonScratch.init(&bytes);
    defer scratch.clear();
    const allocator = scratch.allocator();
    const first = try allocator.alloc(u8, 32);
    @memset(first, 's');
    try std.testing.expect(allocator.resize(first, 8));
    allocator.free(@as([]u8, first[0..8]));
    scratch.reset();
    const second = try allocator.alloc(u8, 4);
    @memset(second, 't');
    const expanded = allocator.remap(second, 48);
    try std.testing.expect(expanded != null);
    @memset(expanded.?, 'u');
    allocator.free(expanded.?);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, bytes.len + 1));
    scratch.clear();
    try std.testing.expectEqualSlices(u8, &(@as([48]u8, @splat(0))), bytes[0..48]);
    try std.testing.expectEqual(@as(u8, 0xa5), bytes[48]);

    // A failed parser may already have decoded sensitive text and freed its
    // arena. The high-water mark must survive that implicit deallocation.
    try std.testing.expectError(error.UnexpectedEndOfInput, std.json.parseFromSlice(
        struct { value: []const u8 },
        allocator,
        "{\"value\":\"sensitive\\ntext\"",
        .{},
    ));
    const used = scratch.used;
    try std.testing.expect(used > 0);
    scratch.clear();
    for (bytes[0..used]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

pub const ModelSelectionAvailability = enum {
    available,
    catalog_loading,
    catalog_unavailable,
    task_unavailable,
};

/// Callback-scoped access to Product Control's global sensitive-text projection.
/// The callbacks expose neither credential bytes nor the composition object.
pub const TextProjection = struct {
    context: *const anyopaque,
    contains_sensitive_fn: *const fn (*const anyopaque, []const u8) bool,
    write_json_fn: *const fn (*const anyopaque, *std.Io.Writer, []const u8) Error!void,
    write_json_output_fn: *const fn (
        *const anyopaque,
        *std.Io.Writer,
        []const u8,
        []const u64,
    ) Error!bool,
    write_json_parts_fn: *const fn (
        *const anyopaque,
        *std.Io.Writer,
        []const u8,
        []const u8,
    ) Error!bool,

    // Include enough bytes before the tail to recognize a secret straddling
    // its UTF-8 boundary. Test projections without a bound scan all text.
    credential_span_fn: ?*const fn (*const anyopaque) usize = null,

    pub fn containsSensitive(self: TextProjection, value: []const u8) bool {
        return self.contains_sensitive_fn(self.context, value);
    }

    pub fn writeJson(
        self: TextProjection,
        writer: *std.Io.Writer,
        value: []const u8,
    ) Error!void {
        return self.write_json_fn(self.context, writer, value);
    }

    fn writeJsonParts(
        self: TextProjection,
        writer: *std.Io.Writer,
        first: []const u8,
        second: []const u8,
    ) Error!bool {
        return self.write_json_parts_fn(self.context, writer, first, second);
    }

    fn writeJsonOutput(
        self: TextProjection,
        writer: *std.Io.Writer,
        value: []const u8,
        commentary_ends: []const u64,
    ) Error!bool {
        return self.write_json_output_fn(
            self.context,
            writer,
            value,
            commentary_ends,
        );
    }
};

/// Callback-scoped reuse of the canonical Product Skill catalog projection.
pub const CatalogProjection = struct {
    context: *const anyopaque,
    write_fn: *const fn (
        *const anyopaque,
        *std.Io.Writer,
        product_skill.catalog.CatalogProjection,
    ) Error!void,

    fn write(
        self: CatalogProjection,
        writer: *std.Io.Writer,
        catalog: product_skill.catalog.CatalogProjection,
    ) Error!void {
        return self.write_fn(self.context, writer, catalog);
    }
};

/// Session observation stays in Product Control. This callback writes either the
/// currently observed request or `null`; it is never retained by Task View.
pub const PendingUiProjection = struct {
    context: *anyopaque,
    write_fn: *const fn (
        *anyopaque,
        *std.Io.Writer,
        *const task_state.Task,
        TextProjection,
    ) Error!void,

    fn write(
        self: PendingUiProjection,
        writer: *std.Io.Writer,
        task: *const task_state.Task,
        text: TextProjection,
    ) Error!void {
        return self.write_fn(self.context, writer, task, text);
    }
};

pub const ActionBlocker = enum {
    busy,
    closing,
    deleting,
    history_read_only,
    no_history,
    unavailable,
};

/// Where opening a Workspace file by its name hands it. One rule decides it
/// for the projection and for the action the projection offers.
pub const FileOpenKind = enum { browser, default_app };
/// What a Workspace's root is. An HTML file directly in it opens by this.
pub const RootKind = enum {
    /// A directory the user chose: the file is all its page may read.
    chosen,
    /// A directory MetaWork made for one Task: its page may read all of it,
    /// as it may of any folder.
    own,
};
pub const FileOpen = struct {
    context: *anyopaque,
    kind_fn: *const fn (*anyopaque, RootKind, []const u8) ?FileOpenKind,
    /// Of the Workspace of the Task projected.
    root: RootKind = .chosen,
};

pub const Input = struct {
    scratch: std.mem.Allocator,
    now_ms: ?u64 = null,
    task: *const task_state.Task,
    recovery: task_recovery.Projection,
    model_selection_availability: ModelSelectionAvailability,
    reasoning_effort: ?task_state.ReasoningEffort = null,
    available_approval_modes: []const task_state.ApprovalMode = &.{},
    shutting_down: bool,
    input_acceptance_reason: ?task_state.SendInputReason = null,
    model_input_blocker: ?task_state.SendInputReason = null,
    session_close_retry_available: bool = false,
    compact_blocker: ?ActionBlocker,
    goal_resumable: bool,
    text: TextProjection,
    output_path_validator: ?*const fn ([]const u8) error{InvalidOutputPath}!void = null,
    file_open: ?FileOpen = null,
    catalog: CatalogProjection,
    pending_ui: PendingUiProjection,
    /// A consumer page is an explicit slice of this Task's stable Run order.
    /// The Task header and its authority are independent of loaded history.
    run_start: usize = 0,
    run_end: usize = std.math.maxInt(usize),
    /// Set by range pages: each projected Run then carries its file
    /// reference index.
    file_references: ?FileReferences = null,
};

pub const FileReferences = struct {
    scratch: std.mem.Allocator,
    paths: FileReferencePaths,
};
/// Where in the Workspace a reference is read. One rule decides it for the
/// projection and for the read.
pub const FileReferencePaths = struct {
    /// Null for a file outside `root`, and for any other no path reads.
    path_fn: *const fn (root: []const u8, kind: task_state.FileReferenceLocatorKind, locator: []const u8, storage: []u8) ?[]const u8,
};

/// Navigation facts deliberately contain no Run text, Tool data, catalog,
/// pending input, or execution configuration. Inspecting terminal headers is
/// bounded by the Task's retained Run slots and never visits their payloads.
pub fn writeSummary(writer: *std.Io.Writer, task: *const task_state.Task, text: TextProjection, archive_blocker: ?ActionBlocker, delete_blocker: ?ActionBlocker) Error!void {
    writer.print("{{\"id\":\"{d}\",\"recentOrder\":\"{d}\",\"title\":", .{ task.durable.id, task.durable.recent_order }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, task.durable.title);
    try writeNavigationSignal(writer, task);
    try writeActionBlocker(writer, "archiveBlocker", archive_blocker);
    try writeActionBlocker(writer, "deleteBlocker", delete_blocker);
    writer.writeAll(",\"projectId\":") catch return error.SnapshotTooLarge;
    if (task.durable.project_id) |id| writer.print("\"{d}\"", .{id}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"workspaceId\":\"{d}\",\"archived\":{},\"pinned\":{},\"lifecycle\":\"{s}\",\"deletionStatus\":\"{s}\",\"historyReadOnly\":{},\"permissionReviewState\":\"{s}\",\"currentRunPhase\":", .{
        task.durable.workspace_id, task.durable.archived, task.durable.pinned, @tagName(task_policy.taskLifecycle(task)), @tagName(task.deletion), task.read_only_history != null, @tagName(task.permissionReviewPhase()),
    }) catch return error.SnapshotTooLarge;
    if (task_policy.currentRunProjection(task)) |current| {
        jsonValue(writer, @tagName(current.phase)) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"activeOperation\":") catch return error.SnapshotTooLarge;
    switch (task.runtime.active_operation) {
        .none => writer.writeAll("null") catch return error.SnapshotTooLarge,
        .run => |id| writer.print("{{\"kind\":\"run\",\"id\":\"{d}\"}}", .{id}) catch return error.SnapshotTooLarge,
        .compact => |id| writer.print("{{\"kind\":\"compact\",\"id\":\"{d}\"}}", .{id}) catch return error.SnapshotTooLarge,
        .restore => |attempt| writer.print("{{\"kind\":\"restore\",\"id\":\"{d}\"}}", .{attempt.id}) catch return error.SnapshotTooLarge,
    }
    writer.writeAll(",\"activeCompactPhase\":") catch return error.SnapshotTooLarge;
    const active_compact = if (task.runtime.active_operation == .compact) task.runtime.active_operation.compact else null;
    var active_phase: ?task_state.CompactPhase = null;
    var last_phase: ?task_state.CompactPhase = null;
    for (task.durable.compacts) |*entry| if (entry.*) |*compact| {
        last_phase = task_state.compactProjectionFacts(compact).phase;
        if (active_compact == compact.id) active_phase = last_phase;
    };
    if (active_phase) |phase| jsonValue(writer, @tagName(phase)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"lastCompactPhase\":") catch return error.SnapshotTooLarge;
    if (last_phase) |phase| jsonValue(writer, @tagName(phase)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"latestTerminal\":") catch return error.SnapshotTooLarge;
    const latest_terminal = if (task_policy.latestTerminalRun(task)) |run| task_state.productTerminalFacts(run) else null;
    if (latest_terminal) |terminal| {
        writer.print("{{\"outcome\":\"{s}\",\"cause\":", .{@tagName(terminal.outcome)}) catch return error.SnapshotTooLarge;
        if (terminal.cause) |cause| jsonValue(writer, @tagName(cause)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"unreadCompletionRunId\":") catch return error.SnapshotTooLarge;
    if (task_policy.unreadCompletionRunId(task)) |id| writer.print("\"{d}\"", .{id}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    try writeSharingRow(writer, task);
    // Only a separate Task has it, as it only leads to another Task of the list.
    if (task.durable.started_by) |by|
        writer.print(",\"startedBy\":{{\"taskId\":\"{d}\",\"runId\":\"{d}\"}}", .{ by.task_id, by.run_id }) catch return error.SnapshotTooLarge;
    if (task.durable.archived) {
        if (lastReplyTime(task)) |timestamp|
            writer.print(",\"lastReplyAtUnixMs\":\"{d}\"", .{timestamp}) catch return error.SnapshotTooLarge;
    }
    try writeSharedCopy(writer, task);
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// Only a Task that shares a conversation has this field: the list is as it
/// was for every other one. Fixed in size, for the list holds every Task.
pub fn writeSharingRow(writer: *std.Io.Writer, task: *const task_state.Task) Error!void {
    if (task.durable.shared.bindingConst() == null) return;
    const shown = task.shared_shown;
    std.json.Stringify.value(.{
        // Not looked at yet is no trouble with the folder.
        .state = if (shown) |value| (if (value.state == .unavailable and value.root == null) null else value.state) else null,
        .product = if (shown) |value| value.product else .other,
    }, .{}, prefixed(writer, ",\"sharing\":") catch return error.SnapshotTooLarge) catch return error.SnapshotTooLarge;
}

fn prefixed(writer: *std.Io.Writer, prefix: []const u8) std.Io.Writer.Error!*std.Io.Writer {
    try writer.writeAll(prefix);
    return writer;
}

/// The longest path of a shared folder a view tells, as JSON.
pub const max_shared_path_bytes: usize = 1024;

/// What the open Task tells of the conversation it shares. What was written
/// there is not in it: `content` names what can be read, page by page.
fn writeSharing(writer: *std.Io.Writer, text: TextProjection, task: *const task_state.Task) Error!void {
    const binding = task.durable.shared.bindingConst() orelse return;
    const shown = task.shared_shown orelse task_state.sharing.shown.Shown{ .state = .unavailable, .checking = true };
    std.json.Stringify.value(.{
        .state = shown.state,
        .product = shown.product,
        .pid = shown.pid,
        .reason = shown.reason,
        .sinceMs = shown.since_ms,
        .wakeups = shown.wakeups,
        .previousExecution = shown.previous_execution,
        .checking = shown.checking,
        .loading = shown.loading,
        .loadFailed = shown.load_failed,
        .newerFormat = shown.newer_format,
        .root = shown.root,
        .takeover = shown.takeover,
        .refusal = shown.refusal,
        .notice = shown.notice,
        .fromCopy = task.sharing_from_copy,
        .wakeupsEnded = task.shared_wakeups_ended,
        .messageReturned = task.shared_message_returned,
        .editReturned = task.shared_edit_returned,
        .loaded = shown.loaded,
        .controls = .{
            .send = shown.controls.send,
            .takeOver = shown.controls.take_over,
            .rename = shown.controls.rename,
            .archive = shown.controls.archive,
            .delete = shown.controls.delete,
            .change = shown.controls.change,
            .copy = shown.controls.copy,
        },
        .content = if (shown.content) |content| .{
            .version = content.version,
            .total = content.total,
            .begins = content.begins,
            .rewritten = content.rewritten,
            .compactBoundary = content.compact_boundary,
            .writer = content.writer,
            .afterRunId = content.after_run,
        } else null,
    }, .{}, prefixed(writer, ",\"sharing\":") catch return error.SnapshotTooLarge) catch return error.SnapshotTooLarge;
    // Inside the object just written.
    writer.undo(1);
    writer.writeAll(",\"folder\":") catch return error.SnapshotTooLarge;
    if (shown.root != null and jsonTextBytes(binding.root) <= max_shared_path_bytes)
        try text.writeJson(writer, binding.root)
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    // Nobody can open it any more: whether MetaWork can go on without it.
    if (shown.state == .too_large) writer.print(",\"canKeep\":{}", .{task_policy.sharedCheckpointUsable(task)}) catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// All that the open Task tells of a conversation it shares, or shared.
pub fn writeShared(writer: *std.Io.Writer, text: TextProjection, task: *const task_state.Task) Error!void {
    try writeSharing(writer, text, task);
    if (task.sharing_ended) writer.writeAll(",\"sharingEnded\":true") catch return error.SnapshotTooLarge;
    if (task.sharing_outgrown) writer.writeAll(",\"sharingOutgrown\":true") catch return error.SnapshotTooLarge;
    if (task.durable.shared == .detached_copy) writer.writeAll(",\"savedHereOnly\":true") catch return error.SnapshotTooLarge;
    try writeSharedSegments(writer, task);
}

/// At most what `text` takes inside a JSON string.
fn jsonTextBytes(text: []const u8) usize {
    var bytes: usize = 0;
    for (text) |byte| bytes += switch (byte) {
        0...0x1f => 6,
        '"', '\\' => 2,
        else => 1,
    };
    return bytes;
}

/// Where in the Task's history others wrote. The text is in the shared copy:
/// `version` names what of it can be read, page by page. A Task that shares
/// nothing any more still has the places, and nothing to read there.
fn writeSharedSegments(writer: *std.Io.Writer, task: *const task_state.Task) Error!void {
    const all = task.durable.foreign_segments.items;
    if (all.len == 0) return;
    const shared = task.durable.shared.bindingConst() != null;
    const adopted: task_state.sharing.shown.Adopted = if (task.shared_shown) |shown| shown.adopted else .{};
    const omitted = all.len -| task_state.sharing.shown.max_segments;
    writer.print(",\"sharedSegments\":{{\"state\":\"{s}\",\"version\":", .{if (shared) @tagName(adopted.state) else "gone"}) catch return error.SnapshotTooLarge;
    if (shared and adopted.version != null)
        writer.print("{d}", .{adopted.version.?}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"omitted\":{d},\"items\":[", .{omitted}) catch return error.SnapshotTooLarge;
    for (all[omitted..], 0..) |segment, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        writer.print("{{\"first\":{d},\"last\":{d},\"kind\":\"{s}\",\"afterRunId\":", .{ segment.first_message, segment.last_message, @tagName(segment.kind) }) catch return error.SnapshotTooLarge;
        try writeInputId(writer, segment.after_run_id);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeAll("]}") catch return error.SnapshotTooLarge;
}

/// What the user can do about, and is told of, the copy a Task shares: left
/// out of a Task that shares nothing.
fn writeSharedCopy(writer: *std.Io.Writer, task: *const task_state.Task) Error!void {
    const binding = task.durable.shared.bindingConst() orelse return;
    const progress = &task.shared_progress;
    writer.print(",\"sharedCopy\":{{\"published\":{},\"archiving\":{},\"deletionHeld\":{},\"refused\":", .{
        binding.published, progress.archive != null, progress.deletion == .held,
    }) catch return error.SnapshotTooLarge;
    if (progress.refused) |refused| {
        writer.print("{{\"change\":\"{s}\",\"why\":\"{s}\"}}}}", .{ @tagName(refused.change), @tagName(refused.why) }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null}") catch return error.SnapshotTooLarge;
}

fn lastReplyTime(task: *const task_state.Task) ?u64 {
    var last_reply: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        const start = run.assistant_output_start orelse continue;
        if (start >= run.assistant.committed_len or task_state.productTerminalFacts(run) == null) continue;
        if (!task_policy.runProjected(task, run)) continue;
        if (last_reply == null or run.id > last_reply.?.id) last_reply = run;
    }
    return if (last_reply) |run| run.finished_at_unix_ms else null;
}

fn writeActionBlocker(writer: *std.Io.Writer, comptime field: []const u8, blocker: ?ActionBlocker) Error!void {
    writer.writeAll(",\"" ++ field ++ "\":") catch return error.SnapshotTooLarge;
    if (blocker) |reason| {
        jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeNavigationSignal(writer: *std.Io.Writer, task: *const task_state.Task) Error!void {
    writer.writeAll(",\"signal\":") catch return error.SnapshotTooLarge;
    if (task_policy.navigationSignal(task)) |signal|
        jsonValue(writer, @tagName(signal)) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeModelError(writer: *std.Io.Writer, text: TextProjection, observation: ?*const task_state.RunModelError) Error!void {
    const detail = observation orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    };
    const value = detail.detail.view();
    var redacted = detail.host_redacted or text.containsSensitive(value.message);
    writer.print("{{\"agentRunId\":\"{d}\",\"category\":\"{s}\",\"message\":", .{ value.run_id, @tagName(value.category) }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, value.message);
    inline for (.{ .{ "code", "code" }, .{ "type", "type" }, .{ "request_id", "requestId" } }) |field| {
        writer.writeAll(",\"" ++ field[1] ++ "\":") catch return error.SnapshotTooLarge;
        if (@field(value, field[0])) |content| {
            redacted = redacted or text.containsSensitive(content);
            try text.writeJson(writer, content);
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    }
    writer.writeAll(",\"httpStatus\":") catch return error.SnapshotTooLarge;
    if (value.http_status) |status| writer.print("{d}", .{status}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"retry\":\"{s}\",\"retryAfterMs\":", .{@tagName(value.retry)}) catch return error.SnapshotTooLarge;
    if (value.retry_after_ms) |delay| writer.print("\"{d}\"", .{delay}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"attempts\":\"{d}\",\"truncated\":{},\"hostRedacted\":{},\"hostTruncated\":{},\"source\":", .{ value.attempts, value.truncated, redacted, detail.host_truncated }) catch return error.SnapshotTooLarge;
    if (detail.source) |source| jsonValue(writer, @tagName(source)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// Whether a Run's own input may be shown outside its full projection.
fn safeReadableInput(text: TextProjection, input: task_state.RunInputRecord) bool {
    return switch (input) {
        // Nothing was written, so nothing is withheld.
        .retry, .goal => true,
        .text => |value| !value.redacted and !text.containsSensitive(value.value),
        .multimodal => |value| blk: {
            if (value.redacted) break :blk false;
            if (value.text) |content| {
                if (text.containsSensitive(content)) break :blk false;
            }
            if (value.skill) |skill| {
                if (text.containsSensitive(skill.skill_id) or text.containsSensitive(skill.catalog_revision) or
                    text.containsSensitive(skill.invocation_name) or text.containsSensitive(skill.display_name))
                    break :blk false;
            }
            for (value.attachments) |attachment| {
                if (attachment.redacted or text.containsSensitive(attachment.display_name)) break :blk false;
            }
            break :blk true;
        },
        .skill => |value| blk: {
            if (value.redacted or text.containsSensitive(value.skill_id) or
                text.containsSensitive(value.catalog_revision) or text.containsSensitive(value.invocation_name) or
                text.containsSensitive(value.display_name)) break :blk false;
            for (value.argument_values) |argument| {
                if (text.containsSensitive(argument)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn writeTerminal(writer: *std.Io.Writer, text: TextProjection, run: *const task_state.RunRecord, terminal: task_state.ProductTerminalFacts) Error!void {
    writer.print("{{\"outcome\":\"{s}\",\"cause\":", .{@tagName(terminal.outcome)}) catch return error.SnapshotTooLarge;
    if (terminal.cause) |cause| jsonValue(writer, @tagName(cause)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"diagnosticDisposition\":\"{s}\",\"modelError\":", .{@tagName(terminal.diagnostic_disposition)}) catch return error.SnapshotTooLarge;
    const payload = task_state.terminalPayload(run).?;
    const detail = payload.model_error;
    try writeModelError(writer, text, detail);
    // The fault the view shows is the one the guidance follows: a hidden
    // fault points nowhere, so its Run asks for a retry.
    const environment_fault = shownEnvironmentFault(text, payload);
    try writeEnvironmentFault(writer, environment_fault);
    const feedback = task_policy.runFeedback(terminal.outcome, terminal.cause, detail, environment_fault);
    writer.print(",\"recordingIncomplete\":{},\"feedback\":{{\"guidance\":\"{s}\",\"reason\":", .{
        run.event_projection_failure != null, @tagName(feedback.guidance),
    }) catch return error.SnapshotTooLarge;
    if (feedback.reason) |reason| jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    if (feedback.collapse_details)
        writer.writeAll(",\"collapseDetails\":true") catch return error.SnapshotTooLarge;
    if (run.unsent_input != null and run.retryableBudgetRefusal())
        writer.writeAll(",\"retryUnsent\":true") catch return error.SnapshotTooLarge;
    // Why the execution process went, as recorded for this Run when the loss
    // was noticed (#701 P3); never the process's state now.
    writer.writeAll("},\"executionLoss\":") catch return error.SnapshotTooLarge;
    if (task_state.executionLoss(run)) |loss|
        jsonValue(writer, @tagName(loss)) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// What may be done about this Run's ended turn now (#701), beside the Run
/// because the answer needs the whole Task: null when nothing is offered and
/// nothing needs saying; otherwise `action` is `retry` or `continue`, or
/// null with the `blocker` that keeps a lost turn from being continued.
fn writeRecovery(writer: *std.Io.Writer, task: *const task_state.Task, run: *const task_state.RunRecord, facts: task_policy.RecoveryFacts) Error!void {
    writer.writeAll(",\"recovery\":") catch return error.SnapshotTooLarge;
    switch (task_policy.recoveryDecision(task, run, facts)) {
        .none => writer.writeAll("null") catch return error.SnapshotTooLarge,
        .retry => writer.writeAll("{\"action\":\"retry\",\"blocker\":null}") catch return error.SnapshotTooLarge,
        .@"continue" => writer.writeAll("{\"action\":\"continue\",\"blocker\":null}") catch return error.SnapshotTooLarge,
        .blocked => |blocker| writer.print("{{\"action\":null,\"blocker\":\"{s}\"}}", .{@tagName(blocker)}) catch return error.SnapshotTooLarge,
    }
}

/// The goal the Task works toward, or nothing at all. Its words are those of
/// the message that set it, as that is shown.
fn writeGoal(writer: *std.Io.Writer, task: *const task_state.Task, input: anytype) Error!void {
    const goal = task.goal orelse return;
    const run = task_state.findRunConst(task.durable.runs, goal.run_id) orelse return;
    const text: []const u8 = switch (run.input) {
        .text => |value| value.value,
        .multimodal => |value| value.text orelse "",
        .skill, .retry, .goal => "",
    };
    writer.writeAll(",\"goal\":{\"objective\":") catch return error.SnapshotTooLarge;
    try input.text.writeJson(writer, task_state.Goal.objectiveOf(text) orelse "");
    writer.print(",\"state\":\"{t}\",\"pausing\":{},\"reason\":", .{ goal.state, goal.pausing }) catch return error.SnapshotTooLarge;
    if (goal.answer != null and (goal.state == .ask or goal.state == .blocked))
        try input.text.writeJson(writer, goal.answer.?.reason())
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    // The time its turns took, and not what passed between them.
    var elapsed: u64 = 0;
    for (task.durable.runs) |*entry| if (entry.*) |*turn| {
        if (turn.id >= goal.run_id) elapsed +|= task_state.runElapsedMs(turn, input.now_ms) orelse 0;
    };
    writer.print(",\"elapsedMs\":\"{d}\",\"resumable\":{}}}", .{ elapsed, input.goal_resumable }) catch return error.SnapshotTooLarge;
}

/// The breaker fault the view may show: none when its tool or code holds a
/// credential.
fn shownEnvironmentFault(text: TextProjection, payload: *const task_state.TerminalPayload) ?*const agent.EnvironmentFault {
    const value = if (payload.environment_fault) |*fault| fault else return null;
    return terminal_rules.shownFault(value, text.containsSensitive(value.toolName()) or text.containsSensitive(value.codeName()));
}

/// The breaker fault as AgentCore named it, plus what it is about. A
/// connector is named by its namespace; the Renderer shows the server's
/// display name when it still knows that namespace.
fn writeEnvironmentFault(writer: *std.Io.Writer, fault: ?*const agent.EnvironmentFault) Error!void {
    writer.writeAll(",\"environmentFault\":") catch return error.SnapshotTooLarge;
    const value = fault orelse return writer.writeAll("null") catch error.SnapshotTooLarge;
    const subject = task_policy.environmentFaultSubject(value);
    writer.print("{{\"kind\":\"{s}\",\"connectorNamespace\":", .{@tagName(subject.kind)}) catch return error.SnapshotTooLarge;
    if (subject.connector_namespace) |namespace| jsonValue(writer, namespace) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"tool\":") catch return error.SnapshotTooLarge;
    jsonValue(writer, value.toolName()) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"code\":") catch return error.SnapshotTooLarge;
    jsonValue(writer, value.codeName()) catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// The readable form of a Run's own input: text as written, a Skill as
/// `/name arguments…`, a multimodal message as its selected Skill's `/name`,
/// its text and then each attachment name. Search matches over it and the Run manifest excerpts its
/// start, so both read this one definition. `sink` takes `append([]const u8)`.
pub fn appendReadableInput(input: *const task_state.RunInputRecord, sink: anytype) void {
    switch (input.*) {
        .retry, .goal => {},
        .text => |value| sink.append(value.value),
        .skill => |value| {
            sink.append("/");
            sink.append(value.invocation_name);
            if (value.argument_values.len > 1 or (value.argument_values.len == 1 and value.argument_values[0].len != 0)) {
                sink.append(" ");
                for (value.argument_values, 0..) |argument, index| {
                    if (index != 0) sink.append(" ");
                    sink.append(argument);
                }
            }
        },
        .multimodal => |value| {
            var present = false;
            if (value.skill) |skill| {
                sink.append("/");
                sink.append(skill.invocation_name);
                present = true;
            }
            if (value.text) |text| if (text.len != 0) {
                if (present) sink.append(" ");
                sink.append(text);
                present = true;
            };
            for (value.attachments) |attachment| if (attachment.display_name.len != 0) {
                if (present) sink.append(" ");
                sink.append(attachment.display_name);
                present = true;
            };
        },
    }
}

/// Upper bound of a manifest excerpt in UTF-8 bytes; the Renderer decoder
/// enforces the same number.
pub const run_excerpt_max_bytes = 180;

/// The start of a readable input with every run of ASCII whitespace folded
/// to one space, cut to `run_excerpt_max_bytes` on a code point boundary.
const ExcerptSink = struct {
    bytes: [run_excerpt_max_bytes]u8 = undefined,
    len: usize = 0,
    space: bool = false,
    full: bool = false,

    fn append(self: *ExcerptSink, value: []const u8) void {
        for (value) |byte| {
            if (self.full) return;
            switch (byte) {
                // Folding happens here, before the bound: whitespace never
                // spends excerpt bytes beyond the one space it collapses to.
                ' ', '\t', '\r', '\n' => self.space = self.len != 0,
                else => {
                    if (self.space) {
                        self.push(' ');
                        self.space = false;
                    }
                    self.push(byte);
                },
            }
        }
    }

    fn push(self: *ExcerptSink, byte: u8) void {
        if (self.full) return;
        if (self.len == self.bytes.len) {
            self.full = true;
            return;
        }
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    fn excerpt(self: *const ExcerptSink) []const u8 {
        var end = self.len;
        if (self.full and end != 0) {
            // Input text is valid UTF-8, so only the cut can leave a partial
            // sequence: drop it rather than emit half a character.
            var lead = end - 1;
            while (lead != 0 and self.bytes[lead] & 0xc0 == 0x80) lead -= 1;
            const width = std.unicode.utf8ByteSequenceLength(self.bytes[lead]) catch 1;
            if (lead + width > end) end = lead;
        }
        while (end != 0 and self.bytes[end - 1] == ' ') end -= 1;
        return self.bytes[0..end];
    }
};

/// Writes the manifest excerpt of a Run's own input, or null when the input
/// may not be shown outside its full projection; empty for a retry, which
/// has none. The whole input is checked
/// before anything is cut: a known credential straddling the cut would no
/// longer match afterwards, so a cut must never precede the check.
fn writeInputExcerpt(writer: *std.Io.Writer, text: TextProjection, input: *const task_state.RunInputRecord) Error!void {
    if (!safeReadableInput(text, input.*)) {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    }
    var sink: ExcerptSink = .{};
    appendReadableInput(input, &sink);
    try text.writeJson(writer, sink.excerpt());
}

pub fn writeRunManifest(writer: *std.Io.Writer, text: TextProjection, task: *const task_state.Task) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    var count: usize = 0;
    for (task.durable.runs) |*entry| {
        const run = &(entry.* orelse continue);
        if (!task_policy.runProjected(task, run)) continue;
        if (count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        count += 1;
        const facts = task_state.runProjectionFacts(run);
        if (run.projection_content_version == 0) return error.SnapshotTooLarge;
        writer.print("{{\"id\":\"{d}\",\"contentVersion\":\"{d}\",\"phase\":\"{s}\",\"permissionProfile\":\"{s}\",\"permissionInteraction\":\"{s}\",\"submittedAtUnixMs\":", .{ run.id, run.projection_content_version, @tagName(facts.phase), @tagName(run.permission_profile), @tagName(run.permission_interaction) }) catch return error.SnapshotTooLarge;
        if (run.submitted_at_unix_ms) |submitted_at|
            writer.print("\"{d}\"", .{submitted_at}) catch return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"excerpt\":") catch return error.SnapshotTooLarge;
        try writeInputExcerpt(writer, text, &run.input);
        writer.writeAll(",\"terminal\":") catch return error.SnapshotTooLarge;
        if (facts.terminal) |terminal| {
            try writeTerminal(writer, text, run, terminal);
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

/// `queue`: where a message stands in the Task's queue, and what an insert
/// would meet now (docs/renderer-bridge-contract.md). Null once it left.
fn writeInputQueue(writer: *std.Io.Writer, task: *const task_state.Task, record: *const task_state.InputSubmission) Error!void {
    writer.writeAll(",\"queue\":") catch return error.SnapshotTooLarge;
    if (!task_policy.inQueue(record)) return writer.writeAll("null") catch error.SnapshotTooLarge;
    const phase: []const u8 = if (task_policy.queuedInputStarting(task, record)) "starting" else switch (record.delivery) {
        .next_run => "queued",
        .current_run => "inserting",
    };
    writer.print("{{\"phase\":\"{s}\",\"insertBlocker\":", .{phase}) catch return error.SnapshotTooLarge;
    if (task_policy.insertBlocker(task, record)) |blocker| jsonValue(writer, @tagName(blocker)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"insertNotice\":") catch return error.SnapshotTooLarge;
    const notice = if (std.mem.eql(u8, phase, "queued")) record.insert_notice else null;
    if (notice) |value| jsonValue(writer, @tagName(value)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

pub fn writeProjection(writer: *std.Io.Writer, input: Input) Error!void {
    const task = input.task;
    const approval_mode = task_state.ApprovalMode.fromFacts(task.durable.permission_profile, task.durable.permission_review_delegated);
    const review_phase = task.permissionReviewPhase();
    const current_run_projection = task_policy.currentRunProjection(task);
    const current_run_phase = if (current_run_projection) |projection|
        projection.phase
    else
        null;
    writer.print("{{\"id\":\"{d}\",\"recentOrder\":\"{d}\",\"title\":", .{
        task.durable.id,
        task.durable.recent_order,
    }) catch return error.SnapshotTooLarge;
    try input.text.writeJson(writer, task.durable.title);
    try writeNavigationSignal(writer, task);
    try writeActionBlocker(writer, "compactBlocker", input.compact_blocker);
    if (task.durable.checkpoint_attempt == .export_size_limit) {
        writer.writeAll(",\"checkpointLimitAtRun\":") catch return error.SnapshotTooLarge;
        if (task.durable.checkpoint) |point| writer.print("\"{d}\"", .{point.session.last_run_id}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    }
    writer.print(",\"approvalRevision\":\"{d}\",\"availableApprovalModes\":[", .{task.durable.approval_revision}) catch return error.SnapshotTooLarge;
    for (input.available_approval_modes, 0..) |mode, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        jsonValue(writer, @tagName(mode)) catch return error.SnapshotTooLarge;
    }
    writer.writeAll("],\"approvalChange\":") catch return error.SnapshotTooLarge;
    if (task.approval_change) |change| {
        const phase: []const u8 = switch (change.phase) {
            .recovering => "recovering",
            .outcome_unknown => "outcome_unknown",
            else => "pending",
        };
        writer.print("{{\"revision\":\"{d}\",\"targetMode\":\"{s}\",\"state\":\"{s}\"}}", .{ change.revision, @tagName(change.target), phase }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"approvalResult\":") catch return error.SnapshotTooLarge;
    if (task.approval_result) |result| {
        const wire = view_contract.ApprovalResult{
            .revision = .{ .value = result.revision },
            .outcome = result.outcome,
            .reason = result.reason,
        };
        std.json.Stringify.value(wire, .{}, writer) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"inputReady\":") catch return error.SnapshotTooLarge;
    writer.writeAll(if (inputReady(task)) "true" else "false") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"inputAcceptance\":{\"available\":") catch return error.SnapshotTooLarge;
    writer.writeAll(if (input.input_acceptance_reason == null) "true" else "false") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"reason\":") catch return error.SnapshotTooLarge;
    if (input.input_acceptance_reason) |reason| jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
    if (input.model_input_blocker) |reason| {
        writer.writeAll(",\"modelInputBlocker\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge;
    }
    if (input.session_close_retry_available)
        writer.writeAll(",\"sessionCloseRetryAvailable\":true") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"inputSubmissions\":[") catch return error.SnapshotTooLarge;
    var first_submission = true;
    for (task.input_submissions.items) |*record| {
        // A goal's round is nobody's message: its Run shows it once it begins.
        if (record.input == .goal or task_state.submissionHasExecution(task, record.submission.operationId())) continue;
        if (!first_submission) writer.writeByte(',') catch return error.SnapshotTooLarge;
        first_submission = false;
        writer.writeAll("{\"submission\":") catch return error.SnapshotTooLarge;
        try writeSubmission(writer, input.text, record.submission);
        writer.writeAll(",\"input\":") catch return error.SnapshotTooLarge;
        try writeInput(writer, input.text, record.input, null);
        writer.print(",\"state\":\"{s}\",\"reason\":", .{@tagName(record.state)}) catch return error.SnapshotTooLarge;
        if (record.reason) |reason| jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        try writeInputQueue(writer, task, record);
        if (record.size_limit) |size| try writeInputSize(writer, size);
        if (record.retry_payload != null and resendAdmitted(task, input.shutting_down))
            writer.writeAll(",\"retryAvailable\":true") catch return error.SnapshotTooLarge;
        if (record.blocking_task_id) |id| {
            std.debug.assert(record.state == .failed and record.reason == .session_close_failed and id != 0);
            writer.print(",\"blockingTaskId\":\"{d}\"", .{id}) catch return error.SnapshotTooLarge;
        }
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
    try writeGoal(writer, task, input);
    writer.writeAll(",\"projectId\":") catch return error.SnapshotTooLarge;
    if (task.durable.project_id) |id| writer.print("\"{d}\"", .{id}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"workspaceId\":\"{d}\",\"permissionProfile\":\"{s}\",\"approvalMode\":\"{s}\",\"permissionReviewState\":\"{s}\",\"binding\":{{\"epoch\":\"{d}\",\"availability\":\"{s}\",\"protocol\":\"{s}\",\"model\":", .{
        task.durable.workspace_id,
        @tagName(task.durable.permission_profile),
        @tagName(approval_mode),
        @tagName(review_phase),
        task.durable.binding_epoch,
        if (task.runtime.executionConst() == null) "unavailable" else "available",
        @tagName(task.durable.execution_protocol),
    }) catch return error.SnapshotTooLarge;
    try input.text.writeJson(writer, task.durable.execution_model);
    writer.print(",\"executionGeneration\":\"{d}\",\"unavailableReason\":", .{task.durable.execution_generation}) catch
        return error.SnapshotTooLarge;
    if (task.runtime.executionConst() == null)
        writer.writeAll("\"runtime_detached\"") catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
    writer.writeAll(",\"permissionReviewExplanation\":") catch return error.SnapshotTooLarge;
    if (review_phase == .needs_user) {
        const review = &task.runtime.permission_review;
        writer.print("{{\"cause\":\"{s}\",\"reason\":", .{@tagName(review.cause)}) catch return error.SnapshotTooLarge;
        if (review.reason_len > 0) try input.text.writeJson(writer, review.reason[0..review.reason_len]) else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    // When the review now under way began, so the card can show how long it
    // has taken. Null whenever nothing is under review or no clock read it.
    writer.writeAll(",\"permissionReviewStartedAtUnixMs\":") catch return error.SnapshotTooLarge;
    if (review_phase == .reviewing and task.runtime.permission_review.observation.started_unix_ms != null)
        writer.print("\"{d}\"", .{task.runtime.permission_review.observation.started_unix_ms.?}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"modelIntent\":") catch return error.SnapshotTooLarge;
    if (task.durable.model_intent) |intent| {
        writer.writeAll("{\"modelRef\":{\"sourceId\":") catch return error.SnapshotTooLarge;
        try input.text.writeJson(writer, intent.source_id);
        writer.writeAll(",\"modelId\":") catch return error.SnapshotTooLarge;
        try input.text.writeJson(writer, intent.model_id);
        writer.print("}},\"selectionRevision\":\"{d}\",\"state\":\"{s}\"}}", .{ intent.revision, if (task.model_intent_prepared) "outcome_unknown" else "committed" }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"reasoningEffort\":") catch return error.SnapshotTooLarge;
    if (input.reasoning_effort) |effort|
        writer.print("\"{s}\"", .{@tagName(effort)}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"modelSelectionAvailability\":\"{s}\"", .{
        @tagName(input.model_selection_availability),
    }) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"mcpAuthority\":") catch return error.SnapshotTooLarge;
    // Null until this process creates the Session or a Run replaces its
    // selection; a cold restore says nothing about MCP before its first Run.
    if (task.runtime.mcp_authority) |authority| switch (authority) {
        .ready_with_selection => writer.writeAll(
            "{\"kind\":\"ready\",\"selection\":\"selected\"}",
        ) catch return error.SnapshotTooLarge,
        .ready_without_selection => writer.writeAll(
            "{\"kind\":\"ready\",\"selection\":\"none\"}",
        ) catch return error.SnapshotTooLarge,
        .unavailable => writer.writeAll(
            "{\"kind\":\"unavailable\",\"selection\":null}",
        ) catch return error.SnapshotTooLarge,
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"skillCatalog\":") catch return error.SnapshotTooLarge;
    try input.catalog.write(writer, catalogProjection(task));
    writer.print(",\"lifecycle\":\"{s}\",\"deletionStatus\":\"{s}\",\"continuationAvailable\":{},\"continuationUnavailableReason\":", .{
        @tagName(task_policy.taskLifecycle(task)),
        @tagName(task.deletion),
        !input.shutting_down and task_policy.taskLifecycle(task) == .open and
            task_policy.continuationAvailable(input.recovery.continuation),
    }) catch return error.SnapshotTooLarge;
    switch (input.recovery.continuation) {
        .available => writer.writeAll("null") catch return error.SnapshotTooLarge,
        .unavailable => |reason| jsonValue(writer, @tagName(reason)) catch
            return error.SnapshotTooLarge,
    }
    writer.print(",\"continuationRecoveryAvailable\":{},\"archived\":{}", .{
        input.recovery.recovery_available,
        task.durable.archived,
    }) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"unreadCompletionRunId\":") catch return error.SnapshotTooLarge;
    if (task_policy.unreadCompletionRunId(task)) |run_id|
        writer.print("\"{d}\"", .{run_id}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"restorePermission\":") catch return error.SnapshotTooLarge;
    if (task.runtime.last_restore_permission) |summary| {
        writer.print("{{\"restoredRules\":\"{d}\",\"invalidatedRules\":\"{d}\"}}", .{
            summary.restored_rules,
            summary.invalidated_rules,
        }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"activeOperation\":") catch return error.SnapshotTooLarge;
    switch (task.runtime.active_operation) {
        .none => writer.writeAll("null") catch return error.SnapshotTooLarge,
        .run => |id| writer.print("{{\"kind\":\"run\",\"id\":\"{d}\"}}", .{id}) catch
            return error.SnapshotTooLarge,
        .compact => |id| writer.print("{{\"kind\":\"compact\",\"id\":\"{d}\"}}", .{id}) catch
            return error.SnapshotTooLarge,
        .restore => |attempt| writer.print(
            "{{\"kind\":\"restore\",\"id\":\"{d}\"}}",
            .{attempt.id},
        ) catch return error.SnapshotTooLarge,
    }
    try writeShared(writer, input.text, task);
    writer.print(",\"currentRunId\":\"{d}\",\"currentRunPhase\":", .{
        if (current_run_phase == null) 0 else task.runtime.active_run_id,
    }) catch return error.SnapshotTooLarge;
    if (current_run_phase) |phase|
        jsonValue(writer, @tagName(phase)) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"context\":") catch return error.SnapshotTooLarge;
    try writeConversationContext(writer, task_policy.contextUsage(task), task.conversation_observation);
    try writeConversationOutputs(writer, input.text, task, input.file_open);
    writer.writeAll(",\"runs\":[") catch return error.SnapshotTooLarge;
    var run_count: usize = 0;
    for (task.durable.runs, 0..) |*entry, run_index| {
        if (run_index < input.run_start or run_index >= input.run_end) continue;
        const run = &(entry.* orelse continue);
        if (!task_policy.runProjected(task, run)) continue;
        if (run_count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        run_count += 1;
        const projection = if (current_run_projection) |current|
            if (run.id == task.runtime.active_run_id)
                current
            else
                task_state.runProjectionFacts(run)
        else
            task_state.runProjectionFacts(run);
        try writeRun(
            writer,
            input.text,
            task,
            run,
            projection,
            resendAdmitted(task, input.shutting_down),
            editAdmitted(task, run, input.shutting_down),
            .{ .accepts_input = input.input_acceptance_reason == null },
            input.now_ms,
            input.output_path_validator,
            input.file_open,
            input.scratch,
            input.file_references,
        );
    }
    writer.writeAll("],\"compacts\":[") catch return error.SnapshotTooLarge;
    var compact_count: usize = 0;
    for (task.durable.compacts) |*entry| {
        const compact = &(entry.* orelse continue);
        if (!task_policy.compactProjected(task, compact)) continue;
        if (compact_count != 0) writer.writeByte(',') catch
            return error.SnapshotTooLarge;
        compact_count += 1;
        try writeCompact(writer, compact);
    }
    writer.writeAll("],\"pendingUi\":") catch return error.SnapshotTooLarge;
    if (current_run_phase == .waiting_ui)
        try input.pending_ui.write(writer, task, input.text)
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"uiHistory\":[") catch return error.SnapshotTooLarge;
    try writeUiHistory(writer, input.text, task);
    writer.writeAll("]}") catch return error.SnapshotTooLarge;
}

fn writeFileChanges(
    writer: *std.Io.Writer,
    text: TextProjection,
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
    output_path_validator: ?*const fn ([]const u8) error{InvalidOutputPath}!void,
) Error!void {
    const observation = run.file_change_observation orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    };
    writer.print("{{\"observation\":\"{s}\",\"changes\":[", .{@tagName(observation)}) catch
        return error.SnapshotTooLarge;
    var count: usize = 0;
    for (run.file_changes) |*entry| {
        const change = &(entry.* orelse continue);
        if (count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        count += 1;
        try writeFileChange(writer, text, task, run, change, output_path_validator);
    }
    writer.writeAll("]}") catch return error.SnapshotTooLarge;
}

/// One recorded change of a file: which file, how it changed and how large it
/// was before and after. What changed inside it is read on its own.
pub fn writeFileChange(
    writer: *std.Io.Writer,
    text: TextProjection,
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
    change: *const task_state.FileChangeView,
    output_path_validator: ?*const fn ([]const u8) error{InvalidOutputPath}!void,
) Error!void {
    writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, change.id);
    writer.print(",\"order\":\"{d}\",\"kind\":\"{s}\",\"status\":\"{s}\",\"displayPath\":", .{
        change.order,
        @tagName(change.kind),
        @tagName(change.status),
    }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, change.display_path);
    writer.writeAll(",\"fromDisplayPath\":") catch return error.SnapshotTooLarge;
    if (change.from_display_path) |path|
        try text.writeJson(writer, path)
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"beforeBytes\":\"{d}\",\"afterBytes\":\"{d}\",\"diffAvailable\":{},\"diffComplete\":{},\"redacted\":{}", .{
        change.before_bytes,
        change.after_bytes,
        change.artifact != null,
        change.diff_complete,
        change.redacted,
    }) catch return error.SnapshotTooLarge;
    if (output_path_validator) |validate| eligibility: {
        if (!task_policy.outputRegistrationCandidate(task, run, change) or
            text.containsSensitive(change.display_path)) break :eligibility;
        validate(change.display_path) catch break :eligibility;
        writer.writeAll(",\"outputRegistrationAdmitted\":true") catch return error.SnapshotTooLarge;
    }
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// Whether a card may offer to remember an allow (the Task runtime's
/// `judgeRememberAllow`), and when not, why. A card that would otherwise
/// offer it states the reason as `onceOnly`.
pub const RememberAllow = enum {
    available,
    /// The reviewer judged the request a deny before handing it to a person.
    reviewer_denied,
    /// The card hides part of the request: a credential MetaWork knows, or
    /// text deeper than the reviewer reads.
    hidden_content,
    /// A command that runs code from a file or from its own text.
    runs_code,
    /// Refused with no reason the card states: arguments that do not
    /// decode, or no judgement made.
    unstated,
};

/// Product's facts about one pending request's choices.
pub const PendingUiChoices = struct {
    /// Raised under the approval policy the Task has since left.
    previous_policy: bool = false,
    /// A presentation Product wrote for the card, as JSON, already projected:
    /// a ManageScheduledTasks request's plan, or what a separate Task starts
    /// with. Written as it is.
    host_presentation: ?[]const u8 = null,
    /// False while nobody can allow it: its card does not say yet what for.
    allow: bool = true,
    /// Product may remember the answer for the Task with Core's candidate:
    /// the Task runtime's `rememberAvailable`. Core must still offer its
    /// Session choice.
    remember: bool = true,
    /// MetaWork's own scope a remembered answer covers (a read's path in a
    /// sensitive place, a fetch's host). The remembered allow is offered,
    /// whatever Core offered; Core is answered once.
    scope: ?permission_decision.Remember = null,
    /// Whether a remembered allow may be offered: the Task runtime's
    /// `judgeRememberAllow`, judged with this same projection. Anything but
    /// `.available`, the default `.unstated` included, offers nothing to
    /// remember.
    remember_allow: RememberAllow = .unstated,
    /// The path a `sensitive_read` scope covers, as the OS names it.
    scope_target: ?[]const u8 = null,
    /// Why MetaWork left the request to a person, when it knows.
    reason: ?permission_decision.Reason = null,
    /// An unattended Run's request: when it ends unanswered if nobody
    /// answers, by the wall clock. Null for a Run the user started.
    unattended_deadline_unix_ms: ?u64 = null,
};

pub fn writePendingUi(
    writer: *std.Io.Writer,
    text: TextProjection,
    request_id: u64,
    run_id: u64,
    order: u64,
    permission: agent.PermissionRequest,
    choices: PendingUiChoices,
) Error!void {
    const previous_policy = choices.previous_policy;
    const candidate_target = if (permission.candidate) |candidate| candidate.target else null;
    const target_sensitive = if (candidate_target) |target| text.containsSensitive(target) else false;
    const visible_candidate = if (target_sensitive) null else permission.candidate;
    var presentation_scratch: [max_permission_presentation_input_bytes]u8 = undefined;
    var presentation_allocator = JsonScratch.init(&presentation_scratch);
    defer presentation_allocator.clear();
    const parsed_presentation = permissionPresentation(permission, presentation_allocator.allocator());
    const presentation_redacted = if (parsed_presentation) |value|
        text.containsSensitive(value.target) or (if (value.description) |description| text.containsSensitive(description) else false)
    else
        false;
    const presentation = if (parsed_presentation) |value|
        if (permissionPresentationFits(value)) parsed_presentation else null
    else
        null;
    const redacted = text.containsSensitive(permission.tool.name) or
        text.containsSensitive(permission.arguments_json) or target_sensitive or presentation_redacted;
    // Whatever the card hides, `judgeRememberAllow` already counted.
    const allow_remembered = choices.remember_allow == .available;
    writer.print("{{\"requestId\":\"{d}\",\"runId\":\"{d}\",\"order\":\"{d}\",\"redacted\":{},", .{
        request_id,
        run_id,
        order,
        redacted,
    }) catch return error.SnapshotTooLarge;
    writer.print("\"kind\":\"permission\",\"toolNamespace\":\"{s}\",\"tool\":", .{
        @tagName(permission.tool.namespace),
    }) catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, permission.tool.name);
    writer.writeAll(",\"toolBinding\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, permission.tool.binding);
    writer.writeAll(",\"args\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, if (presentation_redacted) "***" else permission.arguments_json);
    writer.writeAll(",\"presentation\":") catch return error.SnapshotTooLarge;
    if (choices.host_presentation) |written|
        writer.writeAll(written) catch return error.SnapshotTooLarge
    else
        try writePermissionPresentation(writer, text, presentation);
    if (previous_policy) writer.writeAll(",\"previousPolicy\":true") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"availableChoices\":[") catch return error.SnapshotTooLarge;
    var wrote_choice = false;
    const own_scope = choices.scope != null and !previous_policy;
    // The only answer a card offers to remember is an allow. A remembered
    // denial is never offered, whatever Core offers: a person who wants the
    // model to stop says so in the conversation. Product still accepts one
    // (`prepareUiRecord`), and keeps the denials already remembered.
    const offer_own_scope = own_scope and allow_remembered;
    // A card that would offer to remember an allow but for the judgement says
    // why it allows only once, when it does allow once. Core's candidate
    // counts here even when the card hides its target: that is the
    // judgement's `hidden_content`.
    const offers = struct {
        fn choice(responses: []const agent.PermissionChoice, wanted: agent.PermissionChoice) bool {
            return std.mem.indexOfScalar(agent.PermissionChoice, responses, wanted) != null;
        }
    }.choice;
    const allow_rememberable = offers(permission.responses, .allow_once) and (own_scope or
        (!previous_policy and choices.remember and permission.candidate != null and offers(permission.responses, .allow_session)));
    const once_only: ?RememberAllow = if (allow_rememberable) switch (choices.remember_allow) {
        .reviewer_denied, .hidden_content, .runs_code => choices.remember_allow,
        .available, .unstated => null,
    } else null;
    for (permission.responses) |choice| {
        if (choice == .deny_tool or choice == .allow_tool or choice == .deny_session) continue;
        if (choice == .allow_once and !choices.allow) continue;
        if (choice == .allow_session and
            (own_scope or visible_candidate == null or previous_policy or !choices.remember or !allow_remembered)) continue;
        if (wrote_choice) writer.writeByte(',') catch return error.SnapshotTooLarge;
        jsonValue(writer, @tagName(choice)) catch return error.SnapshotTooLarge;
        wrote_choice = true;
    }
    if (offer_own_scope) {
        if (wrote_choice) writer.writeByte(',') catch return error.SnapshotTooLarge;
        jsonValue(writer, "allow_session") catch return error.SnapshotTooLarge;
        wrote_choice = true;
    }
    writer.print("],\"policyGeneration\":\"{d}\",\"canonicalArgumentsDigest\":", .{
        permission.policy_generation,
    }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, permission.canonical_arguments_digest);
    writer.writeAll(",\"candidate\":") catch return error.SnapshotTooLarge;
    if (visible_candidate) |candidate| {
        writer.writeAll("{\"ruleId\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, candidate.rule_id);
        writer.print(",\"scope\":\"{s}\"", .{@tagName(candidate.scope)}) catch
            return error.SnapshotTooLarge;
        if (candidate.target) |target| {
            writer.writeAll(",\"target\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, target);
        }
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    // The scope the card names is the one its remembered allow covers: none
    // when it offers nothing to remember.
    writer.writeAll(",\"remember\":") catch return error.SnapshotTooLarge;
    if (if (offer_own_scope) choices.scope else null) |scope| switch (scope) {
        .sensitive_read => |read| {
            writer.print("{{\"kind\":\"sensitive_read\",\"place\":\"{s}\",\"access\":\"{s}\",\"target\":", .{ @tagName(read.place), @tagName(read.access) }) catch return error.SnapshotTooLarge;
            const target = choices.scope_target orelse "";
            if (target.len == 0 or text.containsSensitive(target))
                writer.writeAll("null") catch return error.SnapshotTooLarge
            else
                try text.writeJson(writer, target);
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
        .domain => |host| {
            writer.writeAll("{\"kind\":\"domain\",\"host\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, host);
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"onceOnly\":") catch return error.SnapshotTooLarge;
    if (once_only) |value|
        writer.print("\"{s}\"", .{@tagName(value)}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"reason\":") catch return error.SnapshotTooLarge;
    if (choices.reason) |reason| switch (reason) {
        .sensitive_location => |place| writer.print("{{\"kind\":\"sensitive_location\",\"place\":\"{s}\"}}", .{@tagName(place)}) catch return error.SnapshotTooLarge,
        .sensitive_command => |place| writer.print("{{\"kind\":\"sensitive_command\",\"place\":\"{s}\"}}", .{@tagName(place)}) catch return error.SnapshotTooLarge,
        .unverifiable_path => writer.writeAll("{\"kind\":\"unverifiable_path\"}") catch return error.SnapshotTooLarge,
        .unverifiable_url => writer.writeAll("{\"kind\":\"unverifiable_url\"}") catch return error.SnapshotTooLarge,
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"unattendedDeadlineUnixMs\":") catch return error.SnapshotTooLarge;
    if (choices.unattended_deadline_unix_ms) |deadline|
        writer.print("\"{d}\"", .{deadline}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

pub fn writeInput(writer: *std.Io.Writer, text_projection: TextProjection, input: task_state.RunInputRecord, selection_revision: ?u64) Error!void {
    switch (input) {
        .retry => writer.writeAll("{\"kind\":\"retry\"}") catch return error.SnapshotTooLarge,
        .goal => writer.writeAll("{\"kind\":\"goal\"}") catch return error.SnapshotTooLarge,
        .text => |text| {
            writer.writeAll("{\"kind\":\"text\",\"text\":") catch
                return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, text.value);
            try writeQuotes(writer, text_projection, text.quotes);
            writer.print(",\"redacted\":{}}}", .{text.redacted}) catch
                return error.SnapshotTooLarge;
        },
        .multimodal => |multimodal| {
            writer.writeAll("{\"kind\":\"multimodal\",\"text\":") catch
                return error.SnapshotTooLarge;
            if (multimodal.text) |text|
                try text_projection.writeJson(writer, text)
            else
                writer.writeAll("null") catch return error.SnapshotTooLarge;
            writer.writeAll(",\"attachments\":[") catch return error.SnapshotTooLarge;
            for (multimodal.attachments, 0..) |item, index| {
                if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
                writer.print("{{\"kind\":\"{s}\"", .{@tagName(item.kind)}) catch
                    return error.SnapshotTooLarge;
                if (item.format) |format| writer.print(",\"format\":\"{s}\"", .{@tagName(format)}) catch
                    return error.SnapshotTooLarge;
                writer.writeAll(",\"displayName\":") catch return error.SnapshotTooLarge;
                try text_projection.writeJson(writer, item.display_name);
                writer.print(",\"sizeBytes\":\"{d}\"", .{item.size_bytes}) catch
                    return error.SnapshotTooLarge;
                // Whether this image chip has media to ask for. The identity
                // itself stays inside Product: the Renderer addresses it by the
                // Task, the message and the position it already displays.
                const redacted = item.redacted or text_projection.containsSensitive(item.display_name);
                if (item.referenced) writer.writeAll(",\"referenced\":true") catch return error.SnapshotTooLarge;
                if (item.retainedOriginal() != null and !redacted)
                    writer.writeAll(",\"canReference\":true") catch return error.SnapshotTooLarge;
                if (item.kind == .image) writer.print(",\"media\":{}", .{
                    item.media != null and !redacted,
                }) catch return error.SnapshotTooLarge;
                writer.print(",\"redacted\":{}}}", .{redacted}) catch
                    return error.SnapshotTooLarge;
            }
            writer.writeAll("],\"skill\":") catch return error.SnapshotTooLarge;
            if (multimodal.skill) |skill| {
                writer.writeAll("{\"skillId\":") catch return error.SnapshotTooLarge;
                try text_projection.writeJson(writer, skill.skill_id);
                writer.writeAll(",\"catalogRevision\":") catch return error.SnapshotTooLarge;
                try text_projection.writeJson(writer, skill.catalog_revision);
                writer.writeAll(",\"invocationName\":") catch return error.SnapshotTooLarge;
                try text_projection.writeJson(writer, skill.invocation_name);
                writer.writeAll(",\"displayName\":") catch return error.SnapshotTooLarge;
                try text_projection.writeJson(writer, skill.display_name);
                writer.writeByte('}') catch return error.SnapshotTooLarge;
            } else writer.writeAll("null") catch return error.SnapshotTooLarge;
            try writeQuotes(writer, text_projection, multimodal.quotes);
            writer.print(",\"redacted\":{}}}", .{multimodal.redacted}) catch
                return error.SnapshotTooLarge;
        },
        .skill => |skill| {
            writer.writeAll("{\"kind\":\"skill\",\"skillId\":") catch
                return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, skill.skill_id);
            writer.writeAll(",\"catalogRevision\":") catch
                return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, skill.catalog_revision);
            if (selection_revision) |revision| writer.print(",\"selectionRevision\":\"{d}\"", .{revision}) catch return error.SnapshotTooLarge;
            writer.writeAll(",\"invocationName\":") catch
                return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, skill.invocation_name);
            writer.writeAll(",\"displayName\":") catch
                return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, skill.display_name);
            writer.writeAll(",\"argumentValues\":[") catch
                return error.SnapshotTooLarge;
            for (skill.argument_values, 0..) |value, index| {
                if (index != 0) writer.writeByte(',') catch
                    return error.SnapshotTooLarge;
                try text_projection.writeJson(writer, value);
            }
            writer.writeByte(']') catch return error.SnapshotTooLarge;
            try writeQuotes(writer, text_projection, skill.quotes);
            writer.print(",\"redacted\":{}}}", .{skill.redacted}) catch
                return error.SnapshotTooLarge;
        },
    }
}

/// `quotes`: what a message quotes, only where it quotes something.
fn writeQuotes(writer: *std.Io.Writer, text_projection: TextProjection, quotes: []const task_state.quote.Record) Error!void {
    if (quotes.len == 0) return;
    writer.writeAll(",\"quotes\":[") catch return error.SnapshotTooLarge;
    for (quotes, 0..) |value, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        writer.print("{{\"source\":\"{s}\",\"text\":", .{@tagName(value.source)}) catch return error.SnapshotTooLarge;
        try text_projection.writeJson(writer, value.text);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

fn inputReady(task: *const task_state.Task) bool {
    const id = switch (task.runtime.active_operation) {
        .run => |id| id,
        else => return false,
    };
    const run = task_state.findRun(task.durable.runs, id) orelse return false;
    if (run.input == .skill or task_state.terminalPayload(run) != null or
        task.runtime.cancel_requested or task.approval_change != null or
        run.pending_termination.load(.acquire) != .none or
        run.agent_handoff.load(.acquire) != .running) return false;
    var lease = run.execution.?.run_control.tryAcquireLease() orelse return false;
    defer lease.deinit();
    // The view offers an input box only to a Run that says it is ready, so an
    // observation that could not be made offers none.
    const observation = lease.inputObservation() orelse return false;
    return observation.ready;
}

fn writeInputId(writer: *std.Io.Writer, id: ?u64) Error!void {
    if (id) |value| writer.print("\"{d}\"", .{value}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeSubmission(writer: *std.Io.Writer, text: TextProjection, submission: ?task_state.Submission) Error!void {
    const record = submission orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    };
    writer.writeAll("{\"operationId\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, record.operationId());
    writer.writeAll(",\"receivedAtUnixMs\":") catch return error.SnapshotTooLarge;
    try writeInputId(writer, record.received_at_unix_ms);
    writer.writeAll(",\"anchorRunId\":") catch return error.SnapshotTooLarge;
    try writeInputId(writer, record.anchor_run_id);
    writer.print(",\"afterOutputCount\":{d},\"presentationOrder\":", .{record.after_output_count}) catch return error.SnapshotTooLarge;
    try writeInputId(writer, record.presentation_order);
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

pub fn writeSendInputResult(writer: *std.Io.Writer, text: TextProjection, result: task_state.SendInputResult) Error!void {
    writer.print("{{\"taskId\":\"{d}\",\"operationId\":", .{result.task_id}) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, result.operationId());
    writer.print(",\"outcome\":\"{s}\",\"runId\":", .{@tagName(result.outcome)}) catch return error.SnapshotTooLarge;
    try writeInputId(writer, result.run_id);
    writer.writeAll(",\"inputId\":") catch return error.SnapshotTooLarge;
    try writeInputId(writer, result.input_id);
    writer.writeAll(",\"sequence\":") catch return error.SnapshotTooLarge;
    if (result.sequence) |sequence| writer.print("{d}", .{sequence}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"reason\":") catch return error.SnapshotTooLarge;
    if (result.reason) |reason| jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

pub fn writeInputAcceptance(writer: *std.Io.Writer, text: TextProjection, result: task_state.InputAcceptance) Error!void {
    writer.print("{{\"taskId\":\"{d}\",\"operationId\":", .{result.task_id}) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, result.operationId());
    writer.print(",\"outcome\":\"{s}\",\"reason\":", .{@tagName(result.outcome)}) catch return error.SnapshotTooLarge;
    if (result.reason) |reason| jsonValue(writer, @tagName(reason)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    if (result.size_limit) |size| try writeInputSize(writer, size);
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

fn writeInputSize(writer: *std.Io.Writer, size: task_state.InputSizeLimit) Error!void {
    writer.print(",\"inputSize\":{{\"measured\":\"{d}\",\"limit\":\"{d}\"}}", .{ size.measured, size.limit }) catch return error.SnapshotTooLarge;
}

/// A Task admits an explicit resend only while it still accepts ordinary work.
pub fn resendAdmitted(task: *const task_state.Task, shutting_down: bool) bool {
    return !task.durable.archived and task.read_only_history == null and
        task.deletion == .idle and !shutting_down;
}

/// Whether this turn's own message can still be edited and rerun. Computed
/// beside the Run because the answer needs the whole Task. Nothing else about
/// a rewind reaches the Renderer: a replaced turn is not projected at all, so
/// the Conversation it shows is simply the one that exists.
pub fn editAdmitted(
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
    shutting_down: bool,
) bool {
    return resendAdmitted(task, shutting_down) and
        task_policy.editablePosition(task, run) == .position;
}

/// What one instruction source contributed, without its path.
fn writeInstructionUseFields(writer: *std.Io.Writer, use: product_instructions.Use) Error!void {
    writer.print("\"state\":\"{s}\",\"truncated\":{},\"reason\":", .{ @tagName(use.state), use.truncated }) catch
        return error.SnapshotTooLarge;
    if (use.reason) |reason|
        writer.print("\"{s}\"", .{@tagName(reason)}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeInstructions(
    writer: *std.Io.Writer,
    text_projection: TextProjection,
    run: *const task_state.RunRecord,
) Error!void {
    const used = run.instructions orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    };
    writer.writeAll("{\"global\":{") catch return error.SnapshotTooLarge;
    try writeInstructionUseFields(writer, used.global);
    writer.writeAll("},\"project\":") catch return error.SnapshotTooLarge;
    const project = used.project orelse {
        writer.writeAll("null}") catch return error.SnapshotTooLarge;
        return;
    };
    // The file this Run's preparation opened, not one composed from the
    // Task's root now.
    writer.writeAll("{\"path\":") catch return error.SnapshotTooLarge;
    if (run.instructions_project_path) |path|
        try text_projection.writeJson(writer, path)
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte(',') catch return error.SnapshotTooLarge;
    try writeInstructionUseFields(writer, project);
    writer.writeAll("}}") catch return error.SnapshotTooLarge;
}

/// What memory a Run carried: null for history from before this process.
fn writeMemoryUse(writer: *std.Io.Writer, used: ?task_state.MemoryUse) std.Io.Writer.Error!void {
    const value = used orelse return writer.writeAll("null");
    switch (value) {
        .off => try writer.writeAll("{\"state\":\"off\"}"),
        .applied => |applied| try writer.print("{{\"state\":\"applied\",\"global\":{d},\"project\":{d},\"omitted\":{d},\"reinstalled\":{}}}", .{ applied.global, applied.project, applied.omitted, applied.reinstalled }),
        .unavailable => |reason| try writer.print("{{\"state\":\"unavailable\",\"reason\":\"{s}\"}}", .{@tagName(reason)}),
    }
}

/// Whether the turn the edit `refused` was to replace is out of the Conversation
/// all the same. It comes back with the checkpoint made before the edit
/// (`task_state.excludeRunFromConversation`), except in a shared conversation,
/// where taking it back is what others see too, and in one that went on without
/// it before it was shared no longer.
fn replacedTurnGone(task: *const task_state.Task, refused: *const task_state.RunRecord) bool {
    // An edit takes out the turns behind the one it names as well.
    var edited: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.superseded_by_run_id == refused.id and (edited == null or run.id < edited.?.id)) edited = run;
    };
    const turn = edited orelse return false;
    return task.durable.shared.bindingConst() != null or task_policy.turnOutsideShared(task, turn) != null;
}

/// A message AgentCore did not take in: `returned` while its text is still to
/// go back into the input, which it does in a shared conversation only
/// (`task_policy.returnedInput`), and `goBackTo` the message to edit when an
/// earlier one is in the way.
fn writeRefusedInput(writer: *std.Io.Writer, task: *const task_state.Task, run: *const task_state.RunRecord, kind: task_state.RefusedInput) Error!void {
    const returned = task_policy.returnedInput(task, run) != null and run.unsent_input != null and run.submission != null;
    writer.print(",\"refusedInput\":{{\"kind\":\"{t}\",\"returned\":{},\"replacedTurnGone\":{},\"goBackTo\":", .{ kind, returned, replacedTurnGone(task, run) }) catch return error.SnapshotTooLarge;
    if (task_policy.unansweredMessage(task, run)) |id|
        writer.print("\"{d}\"}}", .{id}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null}") catch return error.SnapshotTooLarge;
}

pub fn writeRun(
    writer: *std.Io.Writer,
    text_projection: TextProjection,
    task: *const task_state.Task,
    run: *const task_state.RunRecord,
    projection: task_state.RunProjectionFacts,
    resend_admitted: bool,
    edit_admitted: bool,
    /// What a continue is decided on: the Task's own `inputAcceptance`.
    recovery_facts: task_policy.RecoveryFacts,
    now_ms: ?u64,
    output_path_validator: ?*const fn ([]const u8) error{InvalidOutputPath}!void,
    file_open: ?FileOpen,
    scratch_allocator: std.mem.Allocator,
    /// Range pages carry the Run's file reference index; whole-history
    /// projections leave it out.
    file_references: ?FileReferences,
) Error!void {
    const terminal = projection.terminal;
    writer.print("{{\"id\":\"{d}\",\"conversationCoverage\":\"{s}\",\"phase\":\"{s}\",\"permissionProfile\":\"{s}\",\"permissionInteraction\":\"{s}\",\"editAdmitted\":{},\"execution\":{{\"generation\":\"{d}\",\"protocol\":\"{s}\",\"model\":", .{
        run.id,
        if (run.coverage == .excluded) "excluded" else "included",
        @tagName(projection.phase),
        @tagName(run.permission_profile),
        @tagName(run.permission_interaction),
        edit_admitted,
        run.execution_generation,
        @tagName(run.execution_protocol),
    }) catch return error.SnapshotTooLarge;
    try text_projection.writeJson(writer, run.execution_model);
    writer.writeByte('}') catch return error.SnapshotTooLarge;
    try writeRecovery(writer, task, run, recovery_facts);
    writer.print(",\"forgotten\":{},\"contextCompacted\":{}", .{ task_policy.turnForgotten(task, run), run.context_compacted }) catch return error.SnapshotTooLarge;
    if (task_policy.turnOutsideShared(task, run)) |why|
        writer.print(",\"leftConversation\":\"{t}\"", .{why}) catch return error.SnapshotTooLarge;
    if (run.refusedInput()) |kind| try writeRefusedInput(writer, task, run, kind);
    writer.writeAll(",\"elapsedMs\":") catch return error.SnapshotTooLarge;
    if (task_state.runElapsedMs(run, now_ms)) |elapsed|
        writer.print("\"{d}\"", .{elapsed}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"submittedAtUnixMs\":") catch return error.SnapshotTooLarge;
    if (run.submitted_at_unix_ms) |submitted_at|
        writer.print("\"{d}\"", .{submitted_at}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"finishedAtUnixMs\":") catch return error.SnapshotTooLarge;
    if (terminal != null and run.finished_at_unix_ms != null)
        writer.print("\"{d}\"", .{run.finished_at_unix_ms.?}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"instructions\":") catch return error.SnapshotTooLarge;
    try writeInstructions(writer, text_projection, run);
    writer.writeAll(",\"memory\":") catch return error.SnapshotTooLarge;
    writeMemoryUse(writer, run.memory) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"input\":") catch return error.SnapshotTooLarge;
    try writeInput(writer, text_projection, run.input, null);
    writer.writeAll(",\"submission\":") catch return error.SnapshotTooLarge;
    try writeSubmission(writer, text_projection, run.submission);
    writer.writeAll(",\"additionalInputs\":[") catch return error.SnapshotTooLarge;
    var first_input = true;
    for (run.additional_inputs) |entry| if (entry) |record| {
        if (!first_input) writer.writeByte(',') catch return error.SnapshotTooLarge;
        first_input = false;
        writer.print("{{\"id\":\"{d}\",\"operationId\":", .{record.id}) catch return error.SnapshotTooLarge;
        try text_projection.writeJson(writer, record.operationId());
        writer.writeAll(",\"text\":") catch return error.SnapshotTooLarge;
        try text_projection.writeJson(writer, record.text);
        try writeQuotes(writer, text_projection, record.quotes);
        const continuing = run.input_continuation_pending and record.state == .unadopted and record.raw_input != null;
        writer.print(",\"redacted\":{},\"afterOutputCount\":{d},\"state\":\"{s}\",\"sequence\":", .{ record.redacted, record.after_output_count, if (continuing) "continuing" else @tagName(record.state) }) catch return error.SnapshotTooLarge;
        if (record.sequence) |sequence| writer.print("{d}", .{sequence}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"adoptedTurn\":") catch return error.SnapshotTooLarge;
        if (record.adopted_turn) |turn| writer.print("{d}", .{turn}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"order\":") catch return error.SnapshotTooLarge;
        try writeInputId(writer, record.order);
        writer.writeAll(",\"transferredToRunId\":") catch return error.SnapshotTooLarge;
        try writeInputId(writer, record.transferred_to_run_id);
        writer.writeAll(",\"continuationReason\":") catch return error.SnapshotTooLarge;
        const continuation_reason = record.continuation_cancel_reason orelse run.input_continuation_failure;
        if (record.state == .unadopted and continuation_reason != null)
            jsonValue(writer, @tagName(continuation_reason.?)) catch return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        if (record.retry_input != null and record.retried_as == null and
            record.state == .unadopted and resend_admitted)
            writer.writeAll(",\"retryAvailable\":true") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"submission\":") catch return error.SnapshotTooLarge;
        try writeSubmission(writer, text_projection, record.submission);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    };
    writer.writeByte(']') catch return error.SnapshotTooLarge;
    try writeRunOutput(writer, text_projection, run);
    writer.writeAll(",\"activity\":") catch return error.SnapshotTooLarge;
    const asks = run.id == task.runtime.active_run_id and task_policy.officeWaitingOnUser(task);
    try writeRunActivity(writer, if (asks) .waiting_user else projection.activity);
    writer.writeAll(",\"terminal\":") catch return error.SnapshotTooLarge;
    if (terminal) |value| {
        try writeTerminal(writer, text_projection, run, value);
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"usage\":{{\"input\":\"{d}\",\"output\":\"{d}\",\"cacheRead\":\"{d}\",\"cacheCreation\":\"{d}\"}}", .{
        run.usage.input_tokens,
        run.usage.output_tokens,
        run.usage.cache_read_input_tokens,
        run.usage.cache_creation_input_tokens,
    }) catch return error.SnapshotTooLarge;
    try writeRunProcess(writer, text_projection, task, run, terminal == null, scratch_allocator);
    if (file_references) |references| try writeRunFileReferences(writer, text_projection, run, task.durable.workspace_root, references);
    writer.writeAll(",\"fileChanges\":") catch return error.SnapshotTooLarge;
    try writeFileChanges(writer, text_projection, task, run, output_path_validator);
    writer.writeAll(",\"outputs\":") catch return error.SnapshotTooLarge;
    try writeRunOutputs(writer, text_projection, task, run, file_open);
    writeMediaJobs(writer, run) catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// How many videos and audio files the Run's calls ended without: being made,
/// those whose last look learned nothing, and those nothing will come of.
/// Absent when there is none.
fn writeMediaJobs(writer: *std.Io.Writer, run: *const task_state.RunRecord) std.Io.Writer.Error!void {
    for (run.media_jobs.items) |*job| {
        if (run.leftMediaJob(job)) break;
    } else return;
    for (std.enums.values(agent.MediaJobKind), 0..) |kind, index| {
        var making: usize = 0;
        var unanswered: usize = 0;
        var lost: usize = 0;
        var waiting_for_workspace: usize = 0;
        var saved_waiting_for_workspace: usize = 0;
        for (run.media_jobs.items) |*job| if (job.kind == kind and run.leftMediaJob(job)) {
            if (job.lost) {
                lost += 1;
            } else if (job.workspace_missing) {
                if (job.saved == null) waiting_for_workspace += 1 else saved_waiting_for_workspace += 1;
            } else if (job.unanswered) {
                unanswered += 1;
            } else making += 1;
        };
        try writer.print("{s}\"{t}\":{{\"making\":{d},\"unanswered\":{d},\"lost\":{d},\"waitingForWorkspace\":{d},\"savedWaitingForWorkspace\":{d}}}", .{ if (index == 0) ",\"mediaJobs\":{" else ",", kind, making, unanswered, lost, waiting_for_workspace, saved_waiting_for_workspace });
    }
    try writer.writeByte('}');
}

/// A Run's outputs, each under the identity the conversation knows its path
/// by, in the place the Run first showed it, with the kind and content the Run
/// left there. An earlier output the Run updated follows, at the end of the
/// reply.
fn writeRunOutputs(writer: *std.Io.Writer, text: TextProjection, task: *const task_state.Task, run: *const task_state.RunRecord, file_open: ?FileOpen) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    var output_count: usize = 0;
    for (run.outputs.items, 0..) |*output, index| {
        const canonical = task_policy.conversationOutput(task, output);
        // History from before one record per path can hold a path twice.
        const repeated = for (run.outputs.items[0..index]) |*earlier| {
            if (std.mem.eql(u8, &task_policy.conversationOutput(task, earlier).id, &canonical.id)) break true;
        } else false;
        if (repeated) continue;
        if (output_count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        const hex = std.fmt.bytesToHex(canonical.id, .lower);
        const updated = for (run.updated_outputs) |*value| {
            if (std.mem.eql(u8, &value.id, &hex)) break true;
        } else false;
        const left = task_policy.leftContent(run, output).?;
        try writeOutputRecord(writer, text, canonical.id, output, .{ .kind = left.kind, .digest = left.digest }, .{ .updated = updated, .reply_path = output.nameAsRunEnded(run.id) }, file_open);
        output_count += 1;
    }
    var first_observation = output_count == 0;
    for (run.updated_outputs, 0..) |*updated, index| {
        var id: [16]u8 = undefined;
        _ = std.fmt.hexToBytes(&id, &updated.id) catch continue;
        const shown_here = for (run.outputs.items) |*output| {
            if (std.mem.eql(u8, &task_policy.conversationOutput(task, output).id, &id)) break true;
        } else false;
        if (shown_here) continue;
        for (run.updated_outputs[0..index]) |*previous| {
            if (std.mem.eql(u8, &previous.id, &updated.id)) break;
        } else {
            const output = task_policy.outputByIdentity(task, id) orelse continue;
            if (!first_observation) writer.writeByte(',') catch return error.SnapshotTooLarge;
            try writeOutputRecord(writer, text, output.id, output, .{ .kind = output.kind, .digest = task_policy.latestOutputContent(task, output, run.id) }, .{ .updated = true, .elsewhere = true, .reply_path = output.nameAsRunEnded(run.id) }, file_open);
            first_observation = false;
        }
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

/// Every visible Run's outputs, loaded page or not, once per path: under the
/// first visible showing of the path, in Run order, with the kind of its latest
/// showing and the content the last Run to touch it left. A reply whose Run
/// left other content reads its file again by this one.
fn writeConversationOutputs(writer: *std.Io.Writer, text: TextProjection, task: *const task_state.Task, file_open: ?FileOpen) Error!void {
    var started = false;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (!task_policy.runProjected(task, run)) continue;
        for (run.outputs.items) |*output| {
            if (task_policy.conversationOutput(task, output) != output) continue;
            writer.writeAll(if (started) "," else ",\"conversationOutputs\":[") catch return error.SnapshotTooLarge;
            started = true;
            try writeOutputRecord(writer, text, output.id, output, .{
                .kind = task_policy.latestOutput(task, output).kind,
                .digest = task_policy.latestOutputContent(task, output, null),
            }, .{ .run_id = run.id }, file_open);
        }
    };
    if (started) writer.writeByte(']') catch return error.SnapshotTooLarge;
}

const OutputContent = struct { kind: ?task_state.OutputKind, digest: ?task_state.OutputRecord.Digest };

const OutputPlacement = struct {
    /// Present in the conversation's list, where outputs of every Run meet.
    run_id: ?u64 = null,
    updated: bool = false,
    /// An earlier Run's output listed with this Run: it has no place here.
    elsewhere: bool = false,
    /// What the reply calls it, where a later Run renamed it.
    reply_path: ?[]const u8 = null,
};

/// One output, whatever made it: its kind and place say how it shows. The
/// Renderer never learns how a file became an output. `output` gives the path
/// and the place in its Run's reply; `content` what the file held then.
/// `contentVersion` is the first 8 bytes of that content's SHA-256: it tells
/// one content from another, and proves nothing about a file.
fn writeOutputRecord(writer: *std.Io.Writer, text: TextProjection, id: [16]u8, output: *const task_state.OutputRecord, content: OutputContent, placement: OutputPlacement, file_open: ?FileOpen) Error!void {
    const hidden = output.redacted or output.locator.len == 0 or text.containsSensitive(output.locator);
    writer.print("{{\"id\":\"{s}\"", .{std.fmt.bytesToHex(id, .lower)}) catch return error.SnapshotTooLarge;
    if (placement.run_id) |run_id| writer.print(",\"runId\":\"{d}\"", .{run_id}) catch return error.SnapshotTooLarge;
    if (placement.updated) writer.writeAll(",\"updated\":true") catch return error.SnapshotTooLarge;
    if (file_open) |open| if (!hidden) if (open.kind_fn(open.context, open.root, output.locator)) |kind|
        writer.print(",\"open\":\"{s}\"", .{@tagName(kind)}) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"displayPath\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, if (hidden) "" else output.locator);
    if (placement.reply_path) |path| if (!hidden and !text.containsSensitive(path)) {
        writer.writeAll(",\"replyPath\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, path);
    };
    if (content.kind) |kind|
        writer.print(",\"kind\":\"{s}\"", .{@tagName(kind)}) catch return error.SnapshotTooLarge
    else
        writer.writeAll(",\"kind\":null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"anchor\":") catch return error.SnapshotTooLarge;
    if (output.anchor != null and !placement.elsewhere) {
        const anchor = output.anchor.?;
        writer.print("{{\"afterOutputCount\":{d},\"presentationOrder\":\"{d}\"}}", .{ anchor.after_output_count, anchor.presentation_order }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    if (content.digest) |digest|
        writer.print(",\"sizeBytes\":\"{d}\"", .{digest.size_bytes}) catch return error.SnapshotTooLarge
    else
        writer.writeAll(",\"sizeBytes\":null") catch return error.SnapshotTooLarge;
    if (content.digest != null and !hidden)
        writer.print(",\"contentVersion\":\"{s}\"", .{std.fmt.bytesToHex(content.digest.?.sha256[0..8], .lower)}) catch return error.SnapshotTooLarge
    else
        writer.writeAll(",\"contentVersion\":null") catch return error.SnapshotTooLarge;
    writer.print(",\"redacted\":{}}}", .{hidden}) catch return error.SnapshotTooLarge;
}

/// Callback-scoped immutable Tool facts; no Session or execution capability.
pub const ToolProjection = task_state.ToolView;

pub const ToolStage = enum { identity, bash_input, bash_result, presentation_input, presentation_result, error_detail, details, done };
pub const ToolWritingState = struct { stage: ToolStage = .identity, approval_request_id: ?u64 = null, redacted: bool = false, presentation_open: bool = false, transport_truncated: bool = false };

pub fn writeToolProjection(writer: *std.Io.Writer, text_projection: TextProjection, tool: *const ToolProjection) Error!void {
    var state: ToolWritingState = .{};
    while (state.stage != .done) try writeToolStage(writer, text_projection, tool, &state);
}

/// `path` is a link's; a Tool's references have none.
fn writeFileReferenceEntry(writer: *std.Io.Writer, text: TextProjection, reference: *const task_state.FileReferenceView, path: ?[]const u8) Error!void {
    writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, reference.id);
    writer.writeAll(",\"title\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, reference.title);
    writer.writeAll(",\"displayPath\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, reference.display_path);
    if (path) |value| {
        writer.writeAll(",\"path\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value);
    }
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

/// Source bytes of the distinct file links one Run carries in a range page.
pub const run_file_link_source_bytes: usize = 256 * 1024;
/// Charged per link for its keys and markers on top of its text.
const file_link_entry_bytes: usize = 64;

pub const ProcessEntry = union(enum) {
    tool: *const ToolProjection,
    thinking: *const task_state.ThinkingBlock,
    boundary: u64,

    pub fn order(self: ProcessEntry) u64 {
        return switch (self) {
            .tool => |t| t.order,
            .thinking => |b| b.order,
            .boundary => |n| n,
        };
    }

    fn before(_: void, a: ProcessEntry, b: ProcessEntry) bool {
        return a.order() < b.order();
    }

    pub fn collect(scratch: std.mem.Allocator, run: *const task_state.RunRecord, task: ?*const task_state.Task) !std.ArrayList(ProcessEntry) {
        var items: std.ArrayList(ProcessEntry) = .empty;
        errdefer items.deinit(scratch);
        // Outputs divide nothing: every one reads at the end of the reply.
        for (run.tools) |*slot| if (slot.*) |*tool| {
            try items.append(scratch, .{ .tool = tool });
        };
        for (run.thinking.items) |*block| try items.append(scratch, .{ .thinking = block });
        if (task) |owner| {
            // A queued message is not in the Conversation yet: it divides
            // no process until it leaves the queue.
            for (owner.input_submissions.items) |*message| if (!task_policy.inQueue(message))
                try addSubmissionBoundary(&items, scratch, run.id, message.submission);
            for (run.additional_inputs) |message| if (message) |input| {
                if (input.submission) |sub| try addSubmissionBoundary(&items, scratch, run.id, sub) else if (input.order) |order_value| try items.append(scratch, .{ .boundary = order_value });
            };
            for (owner.durable.ui_history) |*slot| if (slot.*) |*record| {
                if (record.run_id == run.id and record.splitsProcessGroup())
                    try items.append(scratch, .{ .boundary = record.order });
            };
            if (owner.pendingApprovalOrder(run.id)) |order_value|
                try items.append(scratch, .{ .boundary = order_value });
        }
        if (!std.sort.isSorted(ProcessEntry, items.items, {}, before)) std.mem.sort(ProcessEntry, items.items, {}, before);
        return items;
    }

    fn addSubmissionBoundary(items: *std.ArrayList(ProcessEntry), scratch: std.mem.Allocator, run_id: u64, sub: task_state.Submission) !void {
        if (sub.anchor_run_id == run_id) if (sub.presentation_order) |n| try items.append(scratch, .{ .boundary = n });
    }
};

/// The answered request a call was asked with: AgentCore names the call in the
/// request, and the request's record keeps which it was. Null for a call
/// nobody was asked about, and for a request recorded before that was kept.
pub fn stepRequest(task: *const task_state.Task, run: *const task_state.RunRecord, tool: *const ToolProjection) ?*const task_state.UiRecord {
    var asked: ?*const task_state.UiRecord = null;
    for (task.durable.ui_history) |*slot| if (slot.*) |*record| {
        // Asked again, the last answer is the one it went by.
        if (record.run_id == run.id and record.tool_order == tool.order) asked = record;
    };
    return asked;
}

/// The calls of a Run that did not run, as the conversation says in a line of
/// each one's own.
const RefusedCalls = struct {
    orders: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn collect(scratch: std.mem.Allocator, task: *const task_state.Task, run: *const task_state.RunRecord) std.mem.Allocator.Error!RefusedCalls {
        var self: RefusedCalls = .{};
        errdefer self.orders.deinit(scratch);
        for (task.durable.ui_history) |*slot| if (slot.*) |*record| {
            if (record.run_id != run.id) continue;
            const order = record.tool_order orelse continue;
            // Asked again, the last answer is the one it went by.
            if (record.splitsProcessGroup()) try self.orders.put(scratch, order, {}) else _ = self.orders.remove(order);
        };
        return self;
    }
};

const ToolKind = task_state.ToolKind;

pub fn toolKind(name: []const u8) ToolKind {
    const builtins = std.StaticStringMap(ToolKind).initComptime(.{
        .{ "Read", .read },
        .{ "Write", .write },
        .{ "Edit", .edit },
        .{ "Glob", .glob },
        .{ "Grep", .grep },
        .{ "Bash", .bash },
        .{ "BashOutput", .bash_output },
        .{ "KillShell", .kill_shell },
        .{ "WebSearch", .web_search },
        .{ "WebFetch", .web_fetch },
        .{ "ViewImage", .view_image },
        .{ "GenerateImage", .generate_image },
        .{ "GenerateVideo", .generate_video },
        .{ "GenerateAudio", .generate_audio },
        .{ "PresentFiles", .deliver_file },
        // Long-term transition item 「历史中的旧工具名 DeliverFile」
        // (docs/transition-compatibility.md): the tool's name before
        // PresentFiles, in older history, shows as the same kind of step.
        .{ "DeliverFile", .deliver_file },
        .{ "Skill", .skill },
        .{ "ManageMcp", .manage_mcp },
        .{ "ManageScheduledTasks", .scheduled_tasks },
        .{ "ManageMemory", .memory },
        .{ "SearchKnowledge", .knowledge },
    });
    if (builtins.get(name)) |kind| return kind;
    return if (std.mem.startsWith(u8, name, "mcp__")) .mcp else .other;
}

fn runningTarget(tool: *const ToolProjection, allocator: std.mem.Allocator) ?[]const u8 {
    if (tool.input_truncated or tool.input.len > 128 * 1024) return null;
    const parse = struct {
        fn field(comptime T: type, comptime name: []const u8, a: std.mem.Allocator, t: *const ToolProjection) ?[]const u8 {
            const args = std.json.parseFromSliceLeaky(T, a, t.input, .{ .ignore_unknown_fields = true }) catch return null;
            return @field(args, name);
        }
    }.field;
    return switch (toolKind(tool.name)) {
        .bash => blk: {
            const args = std.json.parseFromSliceLeaky(BashInput, allocator, tool.input, .{ .ignore_unknown_fields = true }) catch return null;
            if (args.description) |description| if (description.len != 0) break :blk description;
            break :blk args.command;
        },
        .read => parse(ReadInput, "file_path", allocator, tool),
        .write, .edit => parse(FileMutationInput, "file_path", allocator, tool),
        .view_image => parse(struct { path: []const u8 }, "path", allocator, tool),
        // One path names its target; several name none. Older history names
        // the one path it delivered.
        .deliver_file => parse(struct { path: []const u8 }, "path", allocator, tool) orelse
            if (std.json.parseFromSliceLeaky(struct { paths: []const []const u8 }, allocator, tool.input, .{ .ignore_unknown_fields = true })) |args|
                (if (args.paths.len == 1) args.paths[0] else null)
            else |_|
                null,
        .glob => parse(GlobInput, "pattern", allocator, tool),
        .grep => parse(GrepInput, "pattern", allocator, tool),
        .bash_output, .kill_shell => parse(BackgroundJobInput, "job_id", allocator, tool),
        .web_search => parse(WebSearchInput, "query", allocator, tool),
        .web_fetch => parse(WebFetchInput, "url", allocator, tool),
        .skill => skillInvocationName(allocator, tool.input),
        // The server an add or a remove names; a list names none.
        .manage_mcp => parse(struct { name: ?[]const u8 = null }, "name", allocator, tool),
        .scheduled_tasks => parse(struct { title: ?[]const u8 = null }, "title", allocator, tool),
        // The note a call names; a list names none.
        .memory => parse(struct { id: ?[]const u8 = null }, "id", allocator, tool),
        // The call names the space by an id; what it found, by its name.
        .knowledge => if (tool.content_truncated or tool.content.len > 64 * 1024) null else if (std.json.parseFromSliceLeaky(struct { knowledge_base: []const u8 }, allocator, tool.content, .{ .ignore_unknown_fields = true })) |found| found.knowledge_base else |_| null,
        .other => tool.name,
        // `writeProcessTarget` names a connector's tool.
        .mcp, .generate_image, .generate_video, .generate_audio => null,
    };
}

/// Both the live step and its paged record name the invocation the model
/// requested, even after the Skill catalog changes.
fn skillInvocationName(allocator: std.mem.Allocator, input: []const u8) ?[]const u8 {
    const args = std.json.parseFromSliceLeaky(struct { name: std.json.Value }, allocator, input, .{ .ignore_unknown_fields = true }) catch return null;
    if (args.name != .string) return null;
    const name = args.name.string;
    if (name.len == 0 or name.len > 128 or std.mem.indexOfAny(u8, name, " \t\r\n") != null) return null;
    return name;
}

fn writeProcessTarget(w: *std.Io.Writer, text: TextProjection, tool: *const ToolProjection, scratch: *JsonScratch) Error!void {
    // A connector's tool is named by its record, however long its arguments.
    if (toolKind(tool.name) == .mcp) return writeOptionalProjectedValue(w, text, tool.mcp_tool_name);
    defer scratch.clear();
    const target = runningTarget(tool, scratch.allocator()) orelse return w.writeAll("null") catch error.SnapshotTooLarge;
    if (target.len == 0) return w.writeAll("null") catch error.SnapshotTooLarge;
    var end = @min(target.len, 1024);
    while (end < target.len and target[end] & 0xc0 == 0x80) end -= 1;
    try text.writeJson(w, if (text.containsSensitive(target)) "***" else target[0..end]);
}

/// The connector a call went to, for the Renderer to name; null for a tool
/// that is not a connector's.
fn writeConnectorNamespace(w: *std.Io.Writer, text: TextProjection, tool: *const ToolProjection) Error!void {
    w.writeAll(",\"connectorNamespace\":") catch return error.SnapshotTooLarge;
    try writeOptionalProjectedValue(w, text, task_policy.mcpConnectorNamespace(tool.name));
}

/// Source bytes of the changed files one Run's groups name together. Groups
/// spend it in order, so a line never loses a name it showed; those it does
/// not reach tell their number alone.
pub const run_changed_file_source_bytes: usize = 64 * 1024;
/// Changed files a group names; past them only their number is told.
const max_segment_changed_files = 2;
/// A longer path is counted, not named.
const max_segment_path_bytes = 1024;

/// The one file a step's record names, as the reply names files; null when it
/// names none or several, and when a credential was cleaned from the path:
/// two files may read the same then.
fn stepFile(tool: *const ToolProjection) ?[]const u8 {
    var path: ?[]const u8 = null;
    for (tool.file_refs orelse return null) |*entry| {
        const reference = &(entry.* orelse continue);
        if (reference.display_path.len == 0) continue;
        if (path) |known| if (!std.mem.eql(u8, known, reference.display_path)) return null;
        path = reference.display_path;
    }
    return if (path != null and std.mem.indexOf(u8, path.?, "***") == null) path else null;
}

/// What a group's successful calls did. A file counts once, under the first
/// call that read it or the first that changed it: writing it and editing it
/// twice is one written file. A call whose file is unknown counts by itself.
const CompletedSteps = struct {
    counts: std.EnumArray(ToolKind, u32) = .initFill(0),
    kinds: [std.meta.fields(ToolKind).len]ToolKind = undefined,
    kind_count: usize = 0,
    changed: [max_segment_changed_files]ChangedFile = undefined,
    changed_count: usize = 0,
    /// Every changed file can be named.
    named: bool = true,

    const ChangedFile = struct { kind: ToolKind, path: []const u8 };
    /// The files a group's calls read and changed so far, by their paths in
    /// the calls' own records.
    const Files = struct {
        read: std.StringHashMapUnmanaged(void) = .empty,
        changed: std.StringHashMapUnmanaged(void) = .empty,

        fn deinit(self: *Files, scratch: std.mem.Allocator) void {
            self.read.deinit(scratch);
            self.changed.deinit(scratch);
        }

        fn clear(self: *Files) void {
            self.read.clearRetainingCapacity();
            self.changed.clearRetainingCapacity();
        }
    };

    fn add(self: *CompletedSteps, text: TextProjection, tool: *const ToolProjection, kind: ToolKind, files: *Files, scratch: std.mem.Allocator) std.mem.Allocator.Error!void {
        const changes = kind == .write or kind == .edit;
        const file = if (kind == .read or changes) stepFile(tool) else null;
        if (file) |path| {
            const known = try (if (changes) &files.changed else &files.read).getOrPut(scratch, path);
            if (known.found_existing) return;
        }
        if (self.counts.get(kind) == 0) {
            self.kinds[self.kind_count] = kind;
            self.kind_count += 1;
        }
        self.counts.getPtr(kind).* += 1;
        if (!changes) return;
        const path = file orelse "";
        if (path.len != 0 and self.changed_count < self.changed.len and path.len <= max_segment_path_bytes and !text.containsSensitive(path))
            self.changed[self.changed_count] = .{ .kind = kind, .path = path }
        else
            self.named = false;
        self.changed_count += 1;
    }

    fn write(self: *const CompletedSteps, w: *std.Io.Writer, text: TextProjection, name_bytes: *usize) Error!void {
        w.writeAll("\"completed\":{") catch return error.SnapshotTooLarge;
        for (self.kinds[0..self.kind_count], 0..) |kind, i|
            w.print("{s}\"{s}\":{d}", .{ if (i == 0) "" else ",", @tagName(kind), self.counts.get(kind) }) catch return error.SnapshotTooLarge;
        w.writeAll("},\"changedFiles\":[") catch return error.SnapshotTooLarge;
        if (self.named) {
            const names = self.changed[0..self.changed_count];
            var bytes: usize = 0;
            for (names) |changed| bytes += changed.path.len;
            if (bytes <= name_bytes.*) {
                name_bytes.* -= bytes;
                for (names, 0..) |changed, i| {
                    w.print("{s}{{\"kind\":\"{s}\",\"path\":", .{ if (i == 0) "" else ",", @tagName(changed.kind) }) catch return error.SnapshotTooLarge;
                    try text.writeJson(w, changed.path);
                    w.writeByte('}') catch return error.SnapshotTooLarge;
                }
            }
        }
        w.writeByte(']') catch return error.SnapshotTooLarge;
    }
};

const ProcessSegment = struct {
    anchor: u32 = 0,
    first: u64 = 0,
    last: u64 = 0,
    tools: std.EnumArray(ToolKind, u32) = .initFill(0),
    kinds: [std.meta.fields(ToolKind).len]ToolKind = undefined,
    kind_count: usize = 0,
    completed: CompletedSteps = .{},
    failed: usize = 0,
    thinking: usize = 0,
    thinking_elapsed_ms: ?u64 = 0,
    unfinished: usize = 0,
    last_tool: ?*const ToolProjection = null,
    running: ?*const ToolProjection = null,
    running_count: usize = 0,
    running_index: usize = std.math.maxInt(usize),

    fn write(self: *const ProcessSegment, w: *std.Io.Writer, text: TextProjection, scratch: *JsonScratch, name_bytes: *usize) Error!void {
        w.print("{{\"afterOutputCount\":{d},\"firstOrder\":\"{d}\",\"lastOrder\":\"{d}\",\"tools\":{{", .{ self.anchor, self.first, self.last }) catch return error.SnapshotTooLarge;
        for (self.kinds[0..self.kind_count], 0..) |kind, i| {
            w.print("{s}\"{s}\":{d}", .{ if (i == 0) "" else ",", @tagName(kind), self.tools.get(kind) }) catch return error.SnapshotTooLarge;
        }
        w.writeAll("},") catch return error.SnapshotTooLarge;
        try self.completed.write(w, text, name_bytes);
        w.writeAll(",\"lastTool\":") catch return error.SnapshotTooLarge;
        if (self.last_tool) |tool| {
            try writeProcessTool(w, text, tool, scratch);
            w.print(",\"state\":\"{s}\"}}", .{@tagName(tool.state)}) catch return error.SnapshotTooLarge;
        } else w.writeAll("null") catch return error.SnapshotTooLarge;
        w.writeAll(",\"thinkingElapsedMs\":") catch return error.SnapshotTooLarge;
        try writeInputId(w, self.thinking_elapsed_ms);
        w.print(",\"failed\":{d},\"unfinished\":{d},\"thinking\":{d},\"runningCount\":{d},\"running\":", .{ self.failed, self.unfinished, self.thinking, self.running_count }) catch return error.SnapshotTooLarge;
        if (self.running) |tool| {
            try writeProcessTool(w, text, tool, scratch);
            w.writeAll(",\"startedAtMs\":") catch return error.SnapshotTooLarge;
            try writeInputId(w, tool.started_at_ms);
            w.writeByte('}') catch return error.SnapshotTooLarge;
        } else w.writeAll("null") catch return error.SnapshotTooLarge;
        w.writeByte('}') catch return error.SnapshotTooLarge;
    }
};

/// The step a process line names, left open for what follows it.
fn writeProcessTool(w: *std.Io.Writer, text: TextProjection, tool: *const ToolProjection, scratch: *JsonScratch) Error!void {
    w.print("{{\"order\":\"{d}\",\"kind\":\"{s}\",\"target\":", .{ tool.order, @tagName(toolKind(tool.name)) }) catch return error.SnapshotTooLarge;
    try writeProcessTarget(w, text, tool, scratch);
    try writeConnectorNamespace(w, text, tool);
}

/// One group for each stretch of work between two texts, however many calls
/// it has: their records are read in pages. A call the conversation says did
/// not run is no part of the work.
fn writeProcessSegments(w: *std.Io.Writer, text: TextProjection, run: *const task_state.RunRecord, active: bool, entries: []const ProcessEntry, refused: *const RefusedCalls, scratch: std.mem.Allocator) Error!usize {
    var count: usize = 0;
    var target_buffer: [128 * 1024]u8 = undefined;
    var target_scratch = JsonScratch.init(&target_buffer);
    var segment: ProcessSegment = .{};
    var files: CompletedSteps.Files = .{};
    defer files.deinit(scratch);
    var name_bytes = run_changed_file_source_bytes;
    var boundary = false;
    for (entries) |entry| {
        const anchor = switch (entry) {
            .boundary => {
                boundary = true;
                continue;
            },
            .tool => |t| anchor: {
                count += 1;
                if (refused.orders.contains(t.order)) continue;
                break :anchor t.after_output_count orelse @as(u32, @intCast(run.commentary_count));
            },
            .thinking => |b| b.after_output_count,
        };
        if (segment.first != 0 and (boundary or segment.anchor != anchor)) {
            try segment.write(w, text, &target_scratch, &name_bytes);
            w.writeByte(',') catch return error.SnapshotTooLarge;
            segment = .{};
            files.clear();
        }
        boundary = false;
        segment.anchor = anchor;
        segment.last = entry.order();
        if (segment.first == 0) segment.first = entry.order();
        switch (entry) {
            .tool => |tool| {
                const kind = toolKind(tool.name);
                segment.last_tool = tool;
                if (segment.tools.get(kind) == 0) {
                    segment.kinds[segment.kind_count] = kind;
                    segment.kind_count += 1;
                }
                segment.tools.getPtr(kind).* += 1;
                // A generation left to the Host has made no file: its count shows it.
                const left = (kind == .generate_video or kind == .generate_audio) and agent.mediaJobLeftToHost(tool.content);
                if (tool.state == .completed and !left) try segment.completed.add(text, tool, kind, &files, scratch);
                if (tool.state == .failed) segment.failed += 1;
                if (!active and tool.state == .running) segment.unfinished += 1;
                if (active and tool.state == .running) for (run.in_flight.items, 0..) |digest, i| {
                    if (!std.mem.eql(u8, &digest, &tool.route_digest)) continue;
                    segment.running_count += 1;
                    if (i < segment.running_index) {
                        segment.running = tool;
                        segment.running_index = i;
                    }
                    break;
                };
            },
            .thinking => |block| {
                segment.thinking += 1;
                segment.thinking_elapsed_ms = if (segment.thinking_elapsed_ms != null and block.elapsed_ms != null)
                    segment.thinking_elapsed_ms.? +| block.elapsed_ms.?
                else
                    null;
            },
            .boundary => unreachable,
        }
    }
    if (segment.first != 0) try segment.write(w, text, &target_scratch, &name_bytes);
    return count;
}

fn writeRunProcess(w: *std.Io.Writer, text: TextProjection, task: *const task_state.Task, run: *const task_state.RunRecord, active: bool, scratch: std.mem.Allocator) Error!void {
    var entries = try ProcessEntry.collect(scratch, run, task);
    defer entries.deinit(scratch);
    var refused = try RefusedCalls.collect(scratch, task, run);
    defer refused.orders.deinit(scratch);
    w.print(",\"process\":{{\"revision\":\"{d}\",\"segments\":[", .{run.processRevision()}) catch return error.SnapshotTooLarge;
    const count = if (entries.items.len != 0) try writeProcessSegments(w, text, run, active, entries.items, &refused, scratch) else 0;
    w.writeByte(']') catch return error.SnapshotTooLarge;
    if (active and run.thinking_open) {
        const block = run.thinking.items[run.thinking.items.len - 1];
        const value = block.visible();
        var start = value.len -| 8192;
        while (start < value.len and value[start] & 0xc0 == 0x80) start += 1;
        w.print(",\"thinkingLive\":{{\"order\":\"{d}\",\"startedAtMs\":", .{block.order}) catch return error.SnapshotTooLarge;
        try writeInputId(w, block.started_at_ms);
        w.writeAll(",\"tail\":") catch return error.SnapshotTooLarge;
        const span = if (text.credential_span_fn) |get| get(text.context) else value.len;
        const scan_start = start -| (span -| 1);
        try text.writeJson(w, if (text.containsSensitive(value[scan_start..])) "***" else value[start..]);
        w.writeByte('}') catch return error.SnapshotTooLarge;
    }
    w.print("}},\"toolLog\":{{\"count\":\"{d}\",\"revision\":\"{d}\"}}", .{ count, run.tool_revision }) catch return error.SnapshotTooLarge;
}

pub fn writeThinking(w: *std.Io.Writer, text: TextProjection, block: *const task_state.ThinkingBlock, cut: bool) Error!void {
    w.print("{{\"kind\":\"thinking\",\"order\":\"{d}\",\"afterOutputCount\":{d},\"redacted\":{},\"truncated\":{},\"elapsedMs\":", .{ block.order, block.after_output_count, block.redacted or text.containsSensitive(block.visible()), block.truncated }) catch return error.SnapshotTooLarge;
    try writeInputId(w, block.elapsed_ms);
    if (cut) w.writeAll(",\"transportTruncated\":true") catch return error.SnapshotTooLarge;
    w.writeAll(",\"text\":") catch return error.SnapshotTooLarge;
    try text.writeJson(w, if (cut) "" else block.visible());
    w.writeByte('}') catch return error.SnapshotTooLarge;
}

/// `links` lets body text open the files the Run referenced: one reference per
/// display path, the newest kept, newest first, until the source budget is
/// spent; `linksComplete` says whether any were left. `path` is where the file
/// is in the Workspace. It is empty when there is none to open: the file is
/// outside, its path holds a credential, or the display path stands for files
/// in different places, as a file outside shows by its name alone.
fn writeRunFileReferences(writer: *std.Io.Writer, text: TextProjection, run: *const task_state.RunRecord, root: []const u8, references: FileReferences) Error!void {
    writer.writeAll(",\"fileReferences\":{\"links\":[") catch return error.SnapshotTooLarge;
    var arena: std.heap.ArenaAllocator = .init(references.scratch);
    defer arena.deinit();
    const scratch = arena.allocator();
    const Candidate = struct { order: u64, index: usize, reference: *const task_state.FileReferenceView };
    var candidates: std.ArrayList(Candidate) = .empty;
    var paths: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (run.tools) |*entry| {
        const tool = &(entry.* orelse continue);
        const refs = tool.file_refs orelse continue;
        for (refs, 0..) |*reference_entry, index| {
            const reference = &(reference_entry.* orelse continue);
            // The Renderer keys links by the path it receives. Two different
            // paths read the same only once a credential in them is hidden, so a
            // path holding one is no link: what body text could name is hidden.
            if (reference.display_path.len == 0 or text.containsSensitive(reference.display_path)) continue;
            try candidates.append(scratch, .{ .order = tool.order, .index = index, .reference = reference });
            const storage = try scratch.alloc(u8, reference.locator.len);
            const located = references.paths.path_fn(root, reference.locator_kind, reference.locator, storage) orelse "";
            const path = if (std.mem.eql(u8, located, reference.display_path) or !text.containsSensitive(located)) located else "";
            const known = try paths.getOrPut(scratch, reference.display_path);
            if (!known.found_existing) known.value_ptr.* = path else if (!std.mem.eql(u8, known.value_ptr.*, path)) known.value_ptr.* = "";
        }
    }
    const Newest = struct {
        fn first(_: void, left: Candidate, right: Candidate) bool {
            return left.order > right.order or (left.order == right.order and left.index > right.index);
        }
    };
    std.mem.sort(Candidate, candidates.items, {}, Newest.first);
    var source_bytes: usize = 0;
    var link_count: usize = 0;
    var complete = true;
    for (candidates.items) |candidate| {
        const reference = candidate.reference;
        const path = (paths.fetchRemove(reference.display_path) orelse continue).value;
        const bytes = reference.id.len + reference.title.len + reference.display_path.len + path.len + file_link_entry_bytes;
        if (bytes > run_file_link_source_bytes - source_bytes) {
            complete = false;
            break;
        }
        source_bytes += bytes;
        if (link_count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        link_count += 1;
        try writeFileReferenceEntry(writer, text, reference, path);
    }
    writer.print("],\"linksComplete\":{}}}", .{complete}) catch return error.SnapshotTooLarge;
}

/// One entry of a paged Tool read: the same shape as a snapshot Tool, marked
/// when its text fields were left out so the entry fits one response, with
/// the answered request it was asked with.
pub fn writeToolPageEntry(writer: *std.Io.Writer, text_projection: TextProjection, tool: *const ToolProjection, approval_request_id: ?u64, transport_truncated: bool) Error!void {
    var state: ToolWritingState = .{ .approval_request_id = approval_request_id, .transport_truncated = transport_truncated };
    while (state.stage != .done) try writeToolStage(writer, text_projection, tool, &state);
}

fn writeToolStage(writer: *std.Io.Writer, text_projection: TextProjection, tool: *const ToolProjection, state: *ToolWritingState) Error!void {
    switch (state.stage) {
        .identity => {
            writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, tool.id);
            writer.print(",\"order\":\"{d}\"", .{tool.order}) catch
                return error.SnapshotTooLarge;
            writer.writeAll(",\"afterOutputCount\":") catch return error.SnapshotTooLarge;
            if (tool.after_output_count) |n| writer.print("{d}", .{n}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
            writer.writeAll(",\"name\":") catch return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, tool.name);
            writer.writeAll(",\"mcpToolName\":") catch return error.SnapshotTooLarge;
            try writeOptionalProjectedValue(writer, text_projection, if (toolKind(tool.name) == .mcp) tool.mcp_tool_name else null);
            try writeConnectorNamespace(writer, text_projection, tool);
            writer.writeAll(",\"approvalRequestId\":") catch return error.SnapshotTooLarge;
            try writeInputId(writer, state.approval_request_id);
        },
        .bash_input => state.redacted = (try writeBashInput(writer, text_projection, tool)) or state.redacted,
        .bash_result => state.redacted = (try writeBashResult(writer, text_projection, tool)) or state.redacted,
        .presentation_input => state.redacted = (try writeToolPresentation(writer, text_projection, tool, &state.presentation_open)) or state.redacted,
        .presentation_result => if (state.presentation_open) {
            state.redacted = (try writeToolPresentationResult(writer, text_projection, tool)) or state.redacted;
        },
        .error_detail => state.redacted = (try writeToolErrorDetail(writer, text_projection, tool)) or state.redacted,
        .details => {
            writer.writeAll(",\"input\":") catch return error.SnapshotTooLarge;
            // Decoding can reveal a credential hidden behind JSON escapes. Do not
            // expose its reconstructible raw representation in secondary details.
            try text_projection.writeJson(writer, if (state.redacted) "***" else tool.input);
            writer.writeAll(",\"progress\":") catch return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, tool.progress);
            writer.writeAll(",\"content\":") catch return error.SnapshotTooLarge;
            try text_projection.writeJson(writer, if (state.redacted) "***" else tool.content);
            writer.print(",\"state\":\"{s}\",\"isError\":{},\"elapsedMs\":\"{d}\",\"inputTruncated\":{},\"progressTruncated\":{},\"contentTruncated\":{},\"redacted\":{}", .{
                @tagName(tool.state),
                tool.is_error,
                tool.elapsed_ms,
                tool.input_truncated,
                tool.progress_truncated,
                tool.content_truncated,
                tool.redacted or state.redacted,
            }) catch return error.SnapshotTooLarge;
            if (state.transport_truncated)
                writer.writeAll(",\"transportTruncated\":true") catch return error.SnapshotTooLarge;
            writer.writeAll(",\"fileRefs\":[") catch return error.SnapshotTooLarge;
            var file_ref_count: usize = 0;
            if (tool.file_refs) |refs| for (refs) |*file_ref_entry| {
                const reference = &(file_ref_entry.* orelse continue);
                if (file_ref_count != 0) writer.writeByte(',') catch
                    return error.SnapshotTooLarge;
                file_ref_count += 1;
                try writeFileReferenceEntry(writer, text_projection, reference, null);
            };
            writer.writeAll("]}") catch return error.SnapshotTooLarge;
        },
        .done => return,
    }
    state.stage = @enumFromInt(@intFromEnum(state.stage) + 1);
}

const BashInput = struct {
    command: []const u8,
    description: ?[]const u8 = null,
};

/// Only declared built-in argument shapes produce operation facts. Shell text
/// and Agent descriptions are never classified into effects or safety labels.
const PermissionPresentation = struct {
    kind: enum { command, read, write, edit, web_fetch },
    target: []const u8,
    description: ?[]const u8 = null,
};

fn permissionPresentation(permission: agent.PermissionRequest, allocator: std.mem.Allocator) ?PermissionPresentation {
    const kind = std.meta.stringToEnum(enum { Bash, Read, Write, Edit, WebFetch }, permission.tool.name);
    if (permission.tool.namespace != .builtin or kind == null or permission.arguments_json.len > max_permission_presentation_input_bytes) {
        return null;
    }
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed, .duplicate_field_behavior = .@"error" };
    if (kind.? == .Bash) {
        const parsed = std.json.parseFromSliceLeaky(BashInput, allocator, permission.arguments_json, options) catch return null;
        return .{ .kind = .command, .target = parsed.command, .description = parsed.description };
    }
    if (kind.? == .WebFetch) {
        const parsed = std.json.parseFromSliceLeaky(WebFetchInput, allocator, permission.arguments_json, options) catch return null;
        return .{ .kind = .web_fetch, .target = parsed.url };
    }
    const parsed = std.json.parseFromSliceLeaky(FileMutationInput, allocator, permission.arguments_json, options) catch return null;
    return .{ .kind = switch (kind.?) {
        .Read => .read,
        .Write => .write,
        .Edit => .edit,
        else => unreachable,
    }, .target = parsed.file_path };
}

fn writePermissionPresentation(writer: *std.Io.Writer, text: TextProjection, presentation: ?PermissionPresentation) Error!void {
    const value = presentation orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    };
    writer.print("{{\"kind\":\"{s}\",\"{s}\":", .{ @tagName(value.kind), if (value.kind == .command) "command" else "target" }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, value.target);
    if (value.kind == .command) {
        writer.writeAll(",\"description\":") catch return error.SnapshotTooLarge;
        try writeOptionalProjectedValue(writer, text, value.description);
    }
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

fn permissionPresentationFits(value: PermissionPresentation) bool {
    // A size preflight must use the standard encoder directly. Calling the
    // deferred text projector with a temporary writer corrupts string offsets.
    // Reserve the fixed kind/key spelling; redaction can only shorten strings.
    var storage: [max_permission_presentation_bytes - 128]u8 = undefined;
    defer std.crypto.secureZero(u8, &storage);
    var writer = std.Io.Writer.fixed(&storage);
    std.json.Stringify.value(.{ .target = value.target, .description = value.description }, .{}, &writer) catch return false;
    return true;
}

fn writeOptionalProjectedValue(writer: *std.Io.Writer, text: TextProjection, value: ?[]const u8) Error!void {
    if (value) |present| try text.writeJson(writer, present) else writer.writeAll("null") catch return error.SnapshotTooLarge;
}

const ReadInput = struct {
    file_path: []const u8,
    offset: ?u64 = null,
    limit: ?u64 = null,
};

const FileMutationInput = struct {
    file_path: []const u8,
};

const GlobInput = struct {
    pattern: []const u8,
    path: ?[]const u8 = null,
};

const GrepInput = struct {
    pattern: []const u8,
    path: ?[]const u8 = null,
    glob: ?[]const u8 = null,
};

const BackgroundJobInput = struct {
    job_id: []const u8,
};

const BashOutputResult = struct {
    status: []const u8,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    stdout_truncated: bool = false,
    stderr_truncated: bool = false,

    fn supported(self: BashOutputResult) bool {
        return std.mem.eql(u8, self.status, "running") or
            std.mem.eql(u8, self.status, "exited") or
            std.mem.eql(u8, self.status, "killed");
    }
};

const WebSearchInput = struct {
    query: []const u8,
};

const WebFetchInput = struct {
    url: []const u8,
    prompt: ?[]const u8 = null,
};

const WebFetchResult = struct {
    url: []const u8,
    content: []const u8,
    bytes: ?u64 = null,
};

const ScheduledTasksInput = struct {
    action: []const u8,
    paused: ?bool = null,
};

const ToolErrorEnvelope = struct {
    @"error": struct {
        detail: []const u8,
    },
};

// Only this exact, foreground result envelope is interpreted. Other tool
// results (including background jobs) retain their existing raw detail view.
const BashResult = struct {
    schema_version: []const u8,
    stdout: []const u8,
    stdout_encoding: []const u8,
    stdout_capture_complete: bool,
    stdout_truncated: bool,
    stderr: []const u8,
    stderr_encoding: []const u8,
    stderr_capture_complete: bool,
    stderr_truncated: bool,
    exit_code: i32,

    fn supported(self: BashResult) bool {
        return std.mem.eql(u8, self.schema_version, "metacodes.bash-result.v2") and
            std.mem.eql(u8, self.stdout_encoding, "utf-8") and
            std.mem.eql(u8, self.stderr_encoding, "utf-8");
    }
};

fn writeBashInput(
    writer: *std.Io.Writer,
    text: TextProjection,
    tool: *const task_state.ToolView,
) Error!bool {
    writer.writeAll(",\"bash\":") catch return error.SnapshotTooLarge;
    if (!std.mem.eql(u8, tool.name, "Bash")) {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return false;
    }
    // Parsing is bounded independently of raw evidence retention. The scanner
    // borrows unescaped strings and uses this scratch only when decoding needs
    // storage. Exhaustion is an unavailable presentation, never a Run failure.
    var scratch: [128 * 1024]u8 = undefined;
    var allocator = JsonScratch.init(&scratch);
    defer allocator.clear();
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };
    var redacted = false;
    writer.writeAll("{\"command\":") catch return error.SnapshotTooLarge;
    const input = if (!tool.input_truncated and tool.input.len != 0 and tool.input.len <= scratch.len)
        std.json.parseFromSliceLeaky(BashInput, allocator.allocator(), tool.input, options) catch null
    else
        null;
    if (input) |parsed| {
        redacted = text.containsSensitive(parsed.command);
        try text.writeJson(writer, parsed.command);
        writer.writeAll(",\"description\":") catch return error.SnapshotTooLarge;
        if (parsed.description) |description| {
            redacted = redacted or text.containsSensitive(description);
            try text.writeJson(writer, description);
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    } else writer.writeAll("null,\"description\":null") catch return error.SnapshotTooLarge;
    return redacted;
}

fn writeBashResult(writer: *std.Io.Writer, text: TextProjection, tool: *const task_state.ToolView) Error!bool {
    if (!std.mem.eql(u8, tool.name, "Bash")) return false;
    var scratch: [128 * 1024]u8 = undefined;
    var allocator = JsonScratch.init(&scratch);
    defer allocator.clear();
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };
    var redacted = false;
    writer.writeAll(",\"result\":") catch return error.SnapshotTooLarge;
    const result = if (tool.state != .running and !tool.content_truncated and tool.content.len != 0 and tool.content.len <= scratch.len)
        std.json.parseFromSliceLeaky(BashResult, allocator.allocator(), tool.content, options) catch null
    else
        null;
    if (result) |parsed| {
        const value = parsed;
        if (value.supported()) {
            redacted = redacted or text.containsSensitive(value.stdout) or text.containsSensitive(value.stderr);
            writer.print("{{\"exitCode\":{d},\"stdout\":", .{value.exit_code}) catch return error.SnapshotTooLarge;
            try text.writeJson(writer, value.stdout);
            writer.writeAll(",\"stderr\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, value.stderr);
            writer.print(",\"stdoutIncomplete\":{},\"stderrIncomplete\":{}}}", .{
                value.stdout_truncated or !value.stdout_capture_complete,
                value.stderr_truncated or !value.stderr_capture_complete,
            }) catch return error.SnapshotTooLarge;
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
    return redacted;
}

fn writeToolPresentation(
    writer: *std.Io.Writer,
    text: TextProjection,
    tool: *const task_state.ToolView,
    pending_result: *bool,
) Error!bool {
    writer.writeAll(",\"presentation\":") catch return error.SnapshotTooLarge;
    if (tool.input_truncated or tool.input.len == 0 or tool.input.len > 128 * 1024) {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return false;
    }

    // Bash has its own presentation; unsupported tools must not initialize
    // the generic parser scratch merely to return a null presentation.
    const kind = std.meta.stringToEnum(enum { Read, Write, Edit, Glob, Grep, BashOutput, KillShell, WebSearch, WebFetch, Skill, ManageScheduledTasks, ManageMemory, SearchKnowledge }, tool.name) orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return false;
    };
    var scratch: [128 * 1024]u8 = undefined;
    var allocator = JsonScratch.init(&scratch);
    defer allocator.clear();
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };
    var redacted = false;

    if (kind == .Read) {
        const parsed = std.json.parseFromSliceLeaky(ReadInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.file_path);
        writer.writeAll("{\"kind\":\"read\",\"target\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.file_path);
        try writeOptionalWireNumber(writer, "offset", value.offset);
        try writeOptionalWireNumber(writer, "limit", value.limit);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .Write or kind == .Edit) {
        const parsed = std.json.parseFromSliceLeaky(FileMutationInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.file_path);
        writer.writeAll(if (kind == .Write)
            "{\"kind\":\"write\",\"target\":"
        else
            "{\"kind\":\"edit\",\"target\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.file_path);
        if (kind == .Edit and tool.state == .completed and !tool.redacted and !tool.content_truncated and tool.content.len <= scratch.len) {
            allocator.clear();
            const result = std.json.parseFromSliceLeaky(struct { gitDiff: []const u8 }, allocator.allocator(), tool.content, options) catch null;
            if (result) |edit| if (text.containsSensitive(edit.gitDiff)) {
                redacted = true;
            } else {
                var lines = std.mem.splitScalar(u8, edit.gitDiff, '\n');
                var in_hunk = false;
                var added: usize = 0;
                var removed: usize = 0;
                while (lines.next()) |line| {
                    if (std.mem.startsWith(u8, line, "@@ ")) in_hunk = true else if (in_hunk and line.len > 0) switch (line[0]) {
                        '+' => added += 1,
                        '-' => removed += 1,
                        else => {},
                    };
                }
                if (in_hunk) writer.print(",\"lineChanges\":{{\"added\":{d},\"removed\":{d}}}", .{ added, removed }) catch return error.SnapshotTooLarge;
            };
        }
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .Glob) {
        const parsed = std.json.parseFromSliceLeaky(GlobInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.pattern) or
            if (value.path) |path| text.containsSensitive(path) else false;
        writer.writeAll("{\"kind\":\"glob\",\"pattern\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.pattern);
        try writeOptionalProjectedText(writer, text, "scope", value.path);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .Grep) {
        const parsed = std.json.parseFromSliceLeaky(GrepInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.pattern) or
            (if (value.path) |path| text.containsSensitive(path) else false) or
            (if (value.glob) |glob| text.containsSensitive(glob) else false);
        writer.writeAll("{\"kind\":\"grep\",\"pattern\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.pattern);
        try writeOptionalProjectedText(writer, text, "scope", value.path);
        try writeOptionalProjectedText(writer, text, "include", value.glob);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .BashOutput) {
        const parsed = std.json.parseFromSliceLeaky(BackgroundJobInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.job_id);
        writer.writeAll("{\"kind\":\"bash_output\",\"jobId\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.job_id);
        writer.writeAll(",\"result\":") catch return error.SnapshotTooLarge;
        pending_result.* = true;
        return redacted;
    }
    if (kind == .KillShell) {
        const parsed = std.json.parseFromSliceLeaky(BackgroundJobInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.job_id);
        writer.writeAll("{\"kind\":\"kill_shell\",\"jobId\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.job_id);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .WebSearch) {
        const parsed = std.json.parseFromSliceLeaky(WebSearchInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.query);
        writer.writeAll("{\"kind\":\"web_search\",\"query\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.query);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .Skill) {
        const name = skillInvocationName(allocator.allocator(), tool.input) orelse {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        redacted = text.containsSensitive(name);
        writer.writeAll("{\"kind\":\"skill\",\"target\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, if (redacted) "***" else name);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (kind == .ManageScheduledTasks) {
        // The card reads the Host's result; the call's own fields say only
        // what it asked for.
        const parsed = std.json.parseFromSliceLeaky(ScheduledTasksInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const action = std.meta.stringToEnum(agent.scheduled_tasks.Action, parsed.action) orelse {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        writer.print("{{\"kind\":\"scheduled_tasks\",\"action\":\"{s}\",\"paused\":", .{@tagName(action)}) catch return error.SnapshotTooLarge;
        if (parsed.paused) |paused| writer.print("{}", .{paused}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"result\":") catch return error.SnapshotTooLarge;
        pending_result.* = true;
        return false;
    }
    if (kind == .ManageMemory) {
        // The card reads the Host's result, which carries the note as the
        // store wrote it; the call's own fields say only what it asked for.
        const parsed = std.json.parseFromSliceLeaky(struct { action: []const u8 }, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const action = std.meta.stringToEnum(agent.manage_memory.Action, parsed.action) orelse {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        writer.print("{{\"kind\":\"memory\",\"action\":\"{s}\",\"result\":", .{@tagName(action)}) catch return error.SnapshotTooLarge;
        pending_result.* = true;
        return false;
    }
    if (kind == .SearchKnowledge) {
        writer.writeAll("{\"kind\":\"knowledge\",\"result\":") catch return error.SnapshotTooLarge;
        pending_result.* = true;
        return false;
    }
    if (kind == .WebFetch) {
        const parsed = std.json.parseFromSliceLeaky(WebFetchInput, allocator.allocator(), tool.input, options) catch {
            writer.writeAll("null") catch return error.SnapshotTooLarge;
            return false;
        };
        const value = parsed;
        redacted = text.containsSensitive(value.url) or
            if (value.prompt) |prompt| text.containsSensitive(prompt) else false;
        writer.writeAll("{\"kind\":\"web_fetch\",\"url\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, value.url);
        try writeOptionalProjectedText(writer, text, "prompt", value.prompt);
        writer.writeAll(",\"result\":") catch return error.SnapshotTooLarge;
        pending_result.* = true;
        return redacted;
    }

    writer.writeAll("null") catch return error.SnapshotTooLarge;
    return false;
}

fn writeToolPresentationResult(writer: *std.Io.Writer, text: TextProjection, tool: *const task_state.ToolView) Error!bool {
    var scratch: [128 * 1024]u8 = undefined;
    var allocator = JsonScratch.init(&scratch);
    defer allocator.clear();
    const options = std.json.ParseOptions{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };
    var redacted = false;
    if (std.mem.eql(u8, tool.name, "BashOutput")) {
        const result = if (tool.state != .running and !tool.content_truncated and tool.content.len != 0 and tool.content.len <= scratch.len)
            std.json.parseFromSliceLeaky(BashOutputResult, allocator.allocator(), tool.content, options) catch null
        else
            null;
        if (result) |decoded| {
            const result_value = decoded;
            if (result_value.supported()) {
                redacted = redacted or text.containsSensitive(result_value.stdout) or
                    text.containsSensitive(result_value.stderr);
                writer.writeAll("{\"status\":") catch return error.SnapshotTooLarge;
                try text.writeJson(writer, result_value.status);
                writer.writeAll(",\"stdout\":") catch return error.SnapshotTooLarge;
                try text.writeJson(writer, result_value.stdout);
                writer.writeAll(",\"stderr\":") catch return error.SnapshotTooLarge;
                try text.writeJson(writer, result_value.stderr);
                writer.print(",\"stdoutIncomplete\":{},\"stderrIncomplete\":{}}}", .{
                    result_value.stdout_truncated,
                    result_value.stderr_truncated,
                }) catch return error.SnapshotTooLarge;
            } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (std.mem.eql(u8, tool.name, agent.scheduled_tasks.name) or std.mem.eql(u8, tool.name, agent.manage_memory.name) or std.mem.eql(u8, tool.name, agent.search_knowledge.name)) {
        // The Host's result text, as the model read it: inside AgentCore's
        // error envelope when the call failed.
        const usable = tool.state != .running and !tool.content_truncated and tool.content.len != 0 and tool.content.len <= scratch.len;
        const result: ?[]const u8 = if (!usable) null else if (tool.state == .failed)
            (if (std.json.parseFromSliceLeaky(ToolErrorEnvelope, allocator.allocator(), tool.content, options)) |envelope| envelope.@"error".detail else |_| null)
        else
            tool.content;
        if (result) |value| {
            redacted = text.containsSensitive(value);
            try text.writeJson(writer, value);
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    if (std.mem.eql(u8, tool.name, "WebFetch")) {
        const result = if (tool.state != .running and !tool.content_truncated and tool.content.len != 0 and tool.content.len <= scratch.len)
            std.json.parseFromSliceLeaky(WebFetchResult, allocator.allocator(), tool.content, options) catch null
        else
            null;
        if (result) |decoded| {
            const result_value = decoded;
            redacted = redacted or text.containsSensitive(result_value.url) or
                text.containsSensitive(result_value.content);
            writer.writeAll("{\"url\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, result_value.url);
            try writeOptionalWireNumber(writer, "bytes", result_value.bytes);
            writer.writeAll(",\"content\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, result_value.content);
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
        return redacted;
    }
    unreachable;
}

fn writeToolErrorDetail(
    writer: *std.Io.Writer,
    text: TextProjection,
    tool: *const task_state.ToolView,
) Error!bool {
    writer.writeAll(",\"errorDetail\":") catch return error.SnapshotTooLarge;
    if (tool.state != .failed or tool.content_truncated or tool.content.len == 0 or tool.content.len > 128 * 1024) {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return false;
    }
    var scratch: [128 * 1024]u8 = undefined;
    var allocator = JsonScratch.init(&scratch);
    defer allocator.clear();
    const parsed = std.json.parseFromSliceLeaky(
        ToolErrorEnvelope,
        allocator.allocator(),
        tool.content,
        .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed },
    ) catch {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return false;
    };
    const detail = parsed.@"error".detail;
    try text.writeJson(writer, detail);
    return text.containsSensitive(detail);
}

fn writeOptionalProjectedText(
    writer: *std.Io.Writer,
    text: TextProjection,
    comptime name: []const u8,
    value: ?[]const u8,
) Error!void {
    writer.writeAll(",\"" ++ name ++ "\":") catch return error.SnapshotTooLarge;
    if (value) |present| try text.writeJson(writer, present) else writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeOptionalWireNumber(
    writer: *std.Io.Writer,
    comptime name: []const u8,
    value: ?u64,
) Error!void {
    writer.writeAll(",\"" ++ name ++ "\":") catch return error.SnapshotTooLarge;
    if (value) |present| writer.print("\"{d}\"", .{present}) catch
        return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeRunOutput(
    writer: *std.Io.Writer,
    text: TextProjection,
    run: *const task_state.RunRecord,
) Error!void {
    const committed = run.assistant.list.items[0..run.assistant.committed_len];
    const response_start = run.assistant_output_start orelse committed.len;
    std.debug.assert(response_start <= committed.len);
    std.debug.assert((run.assistant_output_kind == null) ==
        (run.assistant_output_start == null));
    if (run.commentary_count > run.commentary_ends.len)
        return error.SnapshotTooLarge;
    const commentary_ends = run.commentary_ends[0..run.commentary_count];
    const commentary_end = if (commentary_ends.len != 0)
        @as(usize, @intCast(commentary_ends[commentary_ends.len - 1]))
    else
        0;
    if (commentary_end != response_start) return error.SnapshotTooLarge;
    writer.writeAll(",\"output\":{\"commentary\":") catch
        return error.SnapshotTooLarge;
    const output_redacted = try text.writeJsonOutput(
        writer,
        committed,
        commentary_ends,
    );
    writer.writeAll(",\"responseKind\":") catch return error.SnapshotTooLarge;
    if (run.assistant_output_kind) |kind|
        jsonValue(writer, @tagName(kind)) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"provisional\":") catch return error.SnapshotTooLarge;
    const provisional_redacted = try text.writeJsonParts(
        writer,
        run.output_continued.list.items[0..run.output_continued.committed_len],
        run.output_segment.list.items[0..run.output_segment.committed_len],
    );
    writer.print(",\"redacted\":{},\"provisionalRedacted\":{}}}", .{
        run.assistant_redacted or output_redacted,
        run.provisionalRedacted() or provisional_redacted,
    }) catch return error.SnapshotTooLarge;
}

fn writeRunActivity(
    writer: *std.Io.Writer,
    activity: ?task_state.RunActivity,
) Error!void {
    const value = activity orelse {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
        return;
    };
    switch (value) {
        .executing_tools => |tools| {
            writer.writeAll("{\"kind\":\"executing_tools\",\"inFlight\":") catch
                return error.SnapshotTooLarge;
            if (tools.in_flight) |count|
                writer.print("\"{d}\"", .{count}) catch return error.SnapshotTooLarge
            else
                writer.writeAll("null") catch return error.SnapshotTooLarge;
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
        .retrying_provider => |retry| {
            writer.writeAll("{\"kind\":\"retrying_provider\",\"attempt\":") catch
                return error.SnapshotTooLarge;
            try writeOptionalInteger(writer, retry.attempt);
            writer.writeAll(",\"max\":") catch return error.SnapshotTooLarge;
            try writeOptionalInteger(writer, retry.max);
            writer.writeAll(",\"delayMs\":") catch return error.SnapshotTooLarge;
            try writeOptionalInteger(writer, retry.delay_ms);
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
        else => writer.print("{{\"kind\":\"{s}\"}}", .{@tagName(value)}) catch
            return error.SnapshotTooLarge,
    }
}

fn writeConversationContext(
    writer: *std.Io.Writer,
    usage: ?agent.ContextUsage,
    observation: task_state.ConversationObservation,
) Error!void {
    writer.writeAll("{\"usage\":") catch return error.SnapshotTooLarge;
    if (usage) |tokens| {
        writer.print("{{\"usedTokens\":\"{d}\",\"windowTokens\":\"{d}\"}}", .{
            tokens.used_tokens,
            tokens.window_tokens,
        }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"pressure\":") catch return error.SnapshotTooLarge;
    if (observation.pressure) |pressure| {
        writer.print("{{\"sourceRunId\":\"{d}\",\"currentTokens\":\"{d}\",\"warningThreshold\":\"{d}\",\"autoCompactThreshold\":\"{d}\",\"blockingLimit\":\"{d}\",\"severity\":\"{s}\"}}", .{
            pressure.source_run_id,
            pressure.current_tokens,
            pressure.warning_threshold,
            pressure.auto_compact_threshold,
            pressure.blocking_limit,
            @tagName(pressure.severity),
        }) catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

fn writeOptionalInteger(writer: *std.Io.Writer, value: anytype) Error!void {
    if (value) |number|
        writer.print("\"{d}\"", .{number}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
}

fn writeCompact(
    writer: *std.Io.Writer,
    compact: *const task_state.CompactRecord,
) Error!void {
    const projection = task_state.compactProjectionFacts(compact);
    const terminal = projection.terminal;
    writer.print(
        "{{\"operationId\":\"{d}\",\"afterRunId\":\"{d}\",\"conversationCoverage\":\"{s}\",\"phase\":\"{s}\",\"cause\":",
        .{
            compact.id,
            compact.after_run_id,
            if (compact.coverage == .excluded) "excluded" else "included",
            @tagName(projection.phase),
        },
    ) catch return error.SnapshotTooLarge;
    if (if (terminal) |payload| payload.cause else null) |cause|
        jsonValue(writer, @tagName(cause)) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    const before_context_tokens = if (terminal) |payload|
        payload.before_context_tokens
    else
        0;
    const after_context_tokens = if (terminal) |payload|
        payload.after_context_tokens
    else
        0;
    const usage = if (terminal) |payload| payload.usage else task_state.UsageView{};
    writer.print(
        ",\"beforeContextTokens\":\"{d}\",\"afterContextTokens\":\"{d}\",\"usage\":{{\"input\":\"{d}\",\"output\":\"{d}\",\"cacheRead\":\"{d}\",\"cacheCreation\":\"{d}\"}}}}",
        .{
            before_context_tokens,
            after_context_tokens,
            usage.input_tokens,
            usage.output_tokens,
            usage.cache_read_input_tokens,
            usage.cache_creation_input_tokens,
        },
    ) catch return error.SnapshotTooLarge;
}

fn writeUiHistory(
    writer: *std.Io.Writer,
    text: TextProjection,
    task: *const task_state.Task,
) Error!void {
    const history = task.durable.ui_history;
    const start = if (task.durable.ui_history_count == history.len)
        task.durable.ui_history_next
    else
        0;
    var count: usize = 0;
    for (0..task.durable.ui_history_count) |offset| {
        const record = &(history[(start + offset) % history.len] orelse unreachable);
        if (!task_policy.requestProjected(task, record)) continue;
        if (count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        count += 1;
        try writeUiRecord(writer, text, record);
    }
}

/// One permission record as the Renderer reads it (`renderer-bridge-contract.md`).
fn writeUiRecord(
    writer: *std.Io.Writer,
    text: TextProjection,
    record: *const task_state.UiRecord,
) Error!void {
    writer.print("{{\"requestId\":\"{d}\",\"runId\":\"{d}\",\"order\":\"{d}\",\"kind\":\"{s}\",\"state\":\"{s}\",\"detail\":", .{
        record.request_id,
        record.run_id,
        record.order,
        @tagName(record.kind),
        @tagName(record.state),
    }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, record.detailSlice());
    if (record.after_output_count) |count| writer.print(",\"afterOutputCount\":{d}", .{count}) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"answeredBy\":") catch return error.SnapshotTooLarge;
    if (record.answered_by) |source| jsonValue(writer, @tagName(source)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    // Why MetaWork's own rules answered: present exactly on a policy answer.
    writer.writeAll(",\"policyBasis\":") catch return error.SnapshotTooLarge;
    if (record.policy_basis) |basis| jsonValue(writer, @tagName(basis)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    if (record.review_authority) |authority| writer.print(",\"reviewAuthority\":{{\"approvalRevision\":\"{d}\",\"policyGeneration\":\"{d}\"}}", .{ authority.approval_revision, authority.policy_generation }) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"reviewReason\":") catch return error.SnapshotTooLarge;
    if (record.review_reason_len != 0) try text.writeJson(writer, record.review_reason[0..record.review_reason_len]) else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"review\":") catch return error.SnapshotTooLarge;
    if (record.review) |*review| {
        writer.print("{{\"outcome\":\"{s}\",\"cause\":", .{@tagName(review.outcome)}) catch return error.SnapshotTooLarge;
        if (review.cause) |cause| jsonValue(writer, @tagName(cause)) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"reason\":") catch return error.SnapshotTooLarge;
        if (review.reasonText()) |reason| try text.writeJson(writer, reason) else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"durationMs\":") catch return error.SnapshotTooLarge;
        if (review.duration_ms) |duration| writer.print("\"{d}\"", .{duration}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"usage\":") catch return error.SnapshotTooLarge;
        if (review.usage) |usage| writer.print("{{\"input\":\"{d}\",\"output\":\"{d}\",\"cacheRead\":\"{d}\",\"cacheCreation\":\"{d}\"}}", .{
            usage.input_tokens,
            usage.output_tokens,
            usage.cache_read_input_tokens,
            usage.cache_creation_input_tokens,
        }) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"itemCount\":{d},\"detailTruncated\":{},\"redacted\":{},\"agentRequestId\":", .{
        record.item_count,
        record.detail_truncated,
        record.redacted,
    }) catch return error.SnapshotTooLarge;
    try text.writeJson(
        writer,
        record.agent_request_id[0..record.agent_request_id_len],
    );
    writer.writeAll(",\"permission\":") catch return error.SnapshotTooLarge;
    if (record.permission) |permission| {
        writer.writeAll("{\"requestId\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, permission.requestId()) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"matchedRuleId\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, permission.matchedRuleId()) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"toolNamespace\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, @tagName(permission.tool_namespace)) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"toolName\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, permission.toolName()) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"toolBinding\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, permission.toolBinding()) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"canonicalArgumentsDigest\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, permission.canonicalArgumentsDigest()) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"decision\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, @tagName(permission.decision)) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"source\":") catch return error.SnapshotTooLarge;
        jsonValue(writer, @tagName(permission.source)) catch return error.SnapshotTooLarge;
        writer.print(",\"policyGeneration\":\"{d}\",\"usedSessionRule\":{},\"callbackOutcome\":", .{
            permission.policy_generation,
            permission.used_session_rule,
        }) catch return error.SnapshotTooLarge;
        if (permission.callback_outcome) |outcome|
            jsonValue(writer, @tagName(outcome)) catch return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

pub fn catalogProjection(task: *const task_state.Task) product_skill.catalog.CatalogProjection {
    if (task.skills_unavailable) return .{ .availability = .unavailable };
    return if (task.runtime.pinnedCatalogConst()) |snapshot|
        snapshot.view()
    else
        .{ .availability = switch (task.initial_catalog_preparation) {
            .uninitialized => .uninitialized,
            .loading => .loading,
            .unavailable => .unavailable,
        } };
}

fn jsonValue(writer: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(
        value,
        .{ .emit_nonportable_numbers_as_strings = true },
        writer,
    );
}

test "approval result wire keeps nullable reason and exact revision without allocation" {
    var storage: [256]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try std.json.Stringify.value(view_contract.ApprovalResult{
        .revision = .{ .value = std.math.maxInt(u64) },
        .outcome = .completed,
        .reason = null,
    }, .{}, &writer);
    try std.testing.expectEqualStrings("{\"revision\":\"18446744073709551615\",\"outcome\":\"completed\",\"reason\":null}", writer.buffered());
}

test "interrupted Compact serializer matches the independent Renderer fixture" {
    var diagnostic: [0]u8 = .{};
    const compact = task_state.CompactRecord{
        .id = std.math.maxInt(u64),
        .coverage = .excluded,
        .after_run_id = 7,
        .terminal_publication = .init(.published),
        .terminal_observed = true,
        .terminal_diagnostic = &diagnostic,
        .terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = .interrupted,
            .cause = null,
            .before_context_tokens = 100,
            .after_context_tokens = 40,
            .usage = .{ .input_tokens = 5, .output_tokens = 2 },
            .session_disposition_at_completion = .reusable,
        },
    };
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeCompact(&writer, &compact);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("task_view_fixture").interrupted_compact, "\r\n"), writer.buffered());
    writer = std.Io.Writer.fixed(storage[0..8]);
    try std.testing.expectError(error.SnapshotTooLarge, writeCompact(&writer, &compact));
}

test "where others wrote matches the independent Renderer fixture, also when nothing is shared any more" {
    const allocator = std.testing.allocator;
    var task: task_state.Task = undefined;
    task.durable.shared = .{ .shared = try .init(allocator, "0123456789abcdef01234567".*, .metawork, "/shared") };
    defer task.durable.shared.deinit(allocator);
    task.durable.foreign_segments = .empty;
    defer task.durable.foreign_segments.deinit(allocator);
    task.shared_shown = null;
    var storage: [16 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeSharedSegments(&writer, &task);
    try std.testing.expectEqualStrings("", writer.buffered());

    try task.durable.foreign_segments.appendSlice(allocator, &.{
        .{ .after_run_id = null, .first_message = 0, .last_message = 3, .kind = .metacodes },
        .{ .after_run_id = 18446744073709551615, .first_message = 8, .last_message = 8, .kind = .interrupted_run },
    });
    task.shared_shown = .{ .state = .free, .adopted = .{ .state = .ready, .version = 5 } };
    try writeSharedSegments(&writer, &task);
    const prefix = ",\"sharedSegments\":";
    try std.testing.expectEqualStrings(prefix, writer.buffered()[0..prefix.len]);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("task_view_fixture").shared_segments, "\r\n"), writer.buffered()[prefix.len..]);

    task.shared_shown = null;
    writer = std.Io.Writer.fixed(&storage);
    try writeSharedSegments(&writer, &task);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), prefix ++ "{\"state\":\"loading\",\"version\":null,"));
    try std.testing.expect(task.durable.shared.detach(allocator, .absent, true));
    writer = std.Io.Writer.fixed(&storage);
    try writeSharedSegments(&writer, &task);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), prefix ++ "{\"state\":\"gone\",\"version\":null,"));

    // A row says nothing until its conversation was looked at: that is no
    // trouble with the folder, which has a reason.
    task.durable.shared = .{ .shared = try .init(allocator, "0123456789abcdef01234567".*, .metawork, "/r") };
    for ([_]struct { ?task_state.sharing.shown.Shown, []const u8 }{
        .{ null, ",\"sharing\":{\"state\":null,\"product\":\"other\"}" },
        .{ .{ .state = .unavailable }, ",\"sharing\":{\"state\":null,\"product\":\"other\"}" },
        .{ .{ .state = .unavailable, .root = .unavailable }, ",\"sharing\":{\"state\":\"unavailable\",\"product\":\"other\"}" },
        .{ .{ .state = .held_idle, .product = .metacodes }, ",\"sharing\":{\"state\":\"held_idle\",\"product\":\"metacodes\"}" },
    }) |case| {
        task.shared_shown = case[0];
        writer = std.Io.Writer.fixed(&storage);
        try writeSharingRow(&writer, &task);
        try std.testing.expectEqualStrings(case[1], writer.buffered());
    }

    // Only the latest are listed, and how many are not is said.
    task.durable.foreign_segments.clearRetainingCapacity();
    for (0..task_state.sharing.shown.max_segments + 2) |index|
        try task.durable.foreign_segments.append(allocator, .{ .after_run_id = null, .first_message = index, .last_message = index, .kind = .other });
    writer = std.Io.Writer.fixed(&storage);
    try writeSharedSegments(&writer, &task);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"omitted\":2,\"items\":[{\"first\":2,") != null);
}

test "a policy answer names its basis and no other answer does, as the Renderer fixture reads them" {
    const Text = struct {
        fn contains(_: *const anyopaque, _: []const u8) bool {
            return false;
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) Error!void {
            std.json.Stringify.encodeJsonString(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
        fn output(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u64) Error!bool {
            unreachable;
        }
        fn parts(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u8) Error!bool {
            unreachable;
        }
    };
    const text: TextProjection = .{
        .context = undefined,
        .contains_sensitive_fn = Text.contains,
        .write_json_fn = Text.write,
        .write_json_output_fn = Text.output,
        .write_json_parts_fn = Text.parts,
    };
    var records = [_]task_state.UiRecord{
        // Each basis MetaWork's own rules answer for.
        .{ .request_id = 1, .run_id = 7, .order = 1, .kind = .permission, .state = .allowed_once, .answered_by = .policy, .grant_id = 3, .policy_basis = .grant },
        .{ .request_id = 2, .run_id = 7, .order = 2, .kind = .permission, .state = .denied, .answered_by = .policy, .policy_basis = .hard_limit },
        .{ .request_id = 3, .run_id = 7, .order = 3, .kind = .permission, .state = .allowed_once, .answered_by = .policy, .policy_basis = .user_named_host },
        // The reviewer and a person name none.
        .{ .request_id = 4, .run_id = 7, .order = 4, .kind = .permission, .state = .allowed_once, .answered_by = .reviewer },
        .{ .request_id = 5, .run_id = 7, .order = 5, .kind = .permission, .state = .denied, .answered_by = .user },
    };
    const reason = "Within the task.";
    @memcpy(records[3].review_reason[0..reason.len], reason);
    records[3].review_reason_len = reason.len;
    var storage: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writer.writeByte('[');
    for (&records, 0..) |*record, index| {
        if (index != 0) try writer.writeByte(',');
        try writeUiRecord(&writer, text, record);
    }
    try writer.writeByte(']');
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("task_view_fixture").permission_policy_records, "\r\n"), writer.buffered());
}

test "what a turn asked is not projected once an edited message replaced the turn" {
    const allocator = std.testing.allocator;
    var runs: [3]?task_state.RunRecord = @splat(null);
    for (&runs, 1..) |*slot, id| {
        slot.* = @as(task_state.RunRecord, undefined);
        slot.*.?.id = id;
        slot.*.?.coverage = .covered;
        slot.*.?.superseded_by_run_id = null;
        slot.*.?.shared_copy = .unknown;
    }
    var history: [4]?task_state.UiRecord = undefined;
    for (&history, [_]u64{ 2, 3, 1, 2 }, 1..) |*slot, run_id, id|
        slot.* = .{ .request_id = id, .run_id = run_id, .order = id, .kind = .permission, .state = .allowed_once, .answered_by = .user };
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;
    task.durable.shared = .none;
    task.durable.ui_history = &history;
    task.durable.ui_history_count = history.len;
    // The oldest record is the third: the ring has gone round.
    task.durable.ui_history_next = 2;
    const expectRequests = struct {
        fn check(of: *const task_state.Task, expected: []const u64) !void {
            var storage: [4096]u8 = undefined;
            var writer = std.Io.Writer.fixed(&storage);
            try writer.writeByte('[');
            try writeUiHistory(&writer, FixtureText.projection, of);
            try writer.writeByte(']');
            const parsed = try std.json.parseFromSlice([]const struct { requestId: []const u8 }, allocator, writer.buffered(), .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            try std.testing.expectEqual(expected.len, parsed.value.len);
            for (expected, parsed.value) |id, record| try std.testing.expectEqual(id, try std.fmt.parseInt(u64, record.requestId, 10));
        }
    }.check;
    try expectRequests(&task, &.{ 3, 4, 1, 2 });
    runs[1].?.superseded_by_run_id = 3;
    try expectRequests(&task, &.{ 3, 2 });
    // The edit came to nothing, and the turn is back with what it asked.
    runs[2].?.coverage = .excluded;
    try expectRequests(&task, &.{ 3, 4, 1, 2 });
}

test "a sensitive read MetaWork leaves to a person matches the independent Renderer fixture" {
    const Text = struct {
        fn contains(_: *const anyopaque, _: []const u8) bool {
            return false;
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) Error!void {
            std.json.Stringify.encodeJsonString(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
        fn output(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u64) Error!bool {
            unreachable;
        }
        fn parts(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u8) Error!bool {
            unreachable;
        }
    };
    const text: TextProjection = .{
        .context = undefined,
        .contains_sensitive_fn = Text.contains,
        .write_json_fn = Text.write,
        .write_json_output_fn = Text.output,
        .write_json_parts_fn = Text.parts,
    };
    // An explicit ask: Core offers no allow_session; MetaWork offers its own scope.
    const request: agent.PermissionRequest = .{
        .type = "permission",
        .request_id = "r",
        .session_id = "s",
        .run_id = 7,
        .tool_call_id = "t",
        .hard_to_undo = false,
        .tool = .{ .namespace = .builtin, .name = "Read", .binding = "0" ** 64 },
        .canonical_arguments_digest = "4" ** 64,
        .policy_generation = 2,
        .arguments_json = "{\"file_path\":\"~/.ssh/config\"}",
        .responses = &.{ .deny_once, .deny_session, .allow_once, .deny_tool },
        .candidate = .{ .rule_id = "5" ** 64, .scope = .exact_arguments, .target = null },
    };
    var storage: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writePendingUi(&writer, text, 4, 7, 3, request, .{
        .remember_allow = .available,
        .scope = .{ .sensitive_read = .{ .place = .ssh, .key = "c:/users/me/.ssh/config", .access = .read } },
        .scope_target = "C:/Users/me/.ssh/config",
        .reason = .{ .sensitive_location = .ssh },
    });
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("task_view_fixture").permission_sensitive_read, "\r\n"), writer.buffered());

    // Unless the Task runtime judged it statable, nothing is offered to
    // remember, and the card names no scope. A remembered denial never is,
    // though Core offers one.
    writer = std.Io.Writer.fixed(&storage);
    try writePendingUi(&writer, text, 4, 7, 3, request, .{
        .scope = .{ .sensitive_read = .{ .place = .ssh, .key = "c:/users/me/.ssh/config", .access = .read } },
        .scope_target = "C:/Users/me/.ssh/config",
    });
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"remember\":null,\"onceOnly\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "deny_session") == null);
    // A scope of its own the judgement refused says why.
    writer = std.Io.Writer.fixed(&storage);
    try writePendingUi(&writer, text, 4, 7, 3, request, .{
        .remember_allow = .reviewer_denied,
        .scope = .{ .sensitive_read = .{ .place = .ssh, .key = "c:/users/me/.ssh/config", .access = .read } },
        .scope_target = "C:/Users/me/.ssh/config",
    });
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"remember\":null,\"onceOnly\":\"reviewer_denied\"") != null);

    // Without a scope of its own, Core's choices stand and nothing is remembered.
    writer = std.Io.Writer.fixed(&storage);
    try writePendingUi(&writer, text, 4, 7, 3, request, .{ .remember = false, .reason = .unverifiable_path });
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"availableChoices\":[\"deny_once\",\"allow_once\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"remember\":null,\"onceOnly\":null,\"reason\":{\"kind\":\"unverifiable_path\"}") != null);
}

/// Projects text as it stands, for what the Renderer's fixtures pin.
const FixtureText = struct {
    fn contains(_: *const anyopaque, _: []const u8) bool {
        return false;
    }
    fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) Error!void {
        std.json.Stringify.encodeJsonString(value, .{}, writer) catch return error.SnapshotTooLarge;
    }
    fn output(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u64) Error!bool {
        unreachable;
    }
    fn parts(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u8) Error!bool {
        unreachable;
    }

    const projection: TextProjection = .{
        .context = undefined,
        .contains_sensitive_fn = contains,
        .write_json_fn = write,
        .write_json_output_fn = output,
        .write_json_parts_fn = parts,
    };
};

test "a multimodal input with a selected Skill matches the independent Renderer fixture" {
    const text = FixtureText.projection;
    var message = "Summarize the sales by month".*;
    var chart = "chart.png".*;
    var sales = "sales.xlsx".*;
    var attachments = [_]task_state.AttachmentRecord{
        .{ .kind = .image, .format = .png, .display_name = &chart, .size_bytes = 512 },
        .{ .kind = .file, .format = null, .display_name = &sales, .size_bytes = 2403 },
    };
    var skill_id = ("0123456789abcdef" ** 4).*;
    var revision = "catalog-7".*;
    var invocation = "xlsx".*;
    var display = "XLSX".*;
    const input: task_state.RunInputRecord = .{ .multimodal = .{
        .text = &message,
        .attachments = &attachments,
        .skill = .{
            .skill_id = &skill_id,
            .catalog_revision = &revision,
            .invocation_name = &invocation,
            .display_name = &display,
        },
    } };
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeInput(&writer, text, input, null);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("task_view_fixture").multimodal_skill_input, "\r\n"), writer.buffered());
    try std.testing.expect(safeReadableInput(text, input));

    // Search and the manifest read the Skill first, as the user wrote it.
    const Sink = struct {
        buffer: std.Io.Writer,
        fn append(self: *@This(), value: []const u8) void {
            self.buffer.writeAll(value) catch unreachable;
        }
    };
    var readable: [256]u8 = undefined;
    var sink: Sink = .{ .buffer = std.Io.Writer.fixed(&readable) };
    appendReadableInput(&input, &sink);
    try std.testing.expectEqualStrings("/xlsx Summarize the sales by month chart.png sales.xlsx", sink.buffer.buffered());

    // Without a selection the same message projects an explicit null.
    var plain = input;
    plain.multimodal.skill = null;
    writer = std.Io.Writer.fixed(&storage);
    try writeInput(&writer, text, plain, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), ",\"skill\":null,\"redacted\":false}") != null);
}

test "a message projects what it quotes beside its words, and no reader of the words finds it" {
    const text = FixtureText.projection;
    var quotes = [_]task_state.quote.Record{
        .{ .source = .assistant, .text = @constCast("1. Change the port\n2. Restart") },
        .{ .source = .user, .text = @constCast("Keep port 3000") },
        .{ .source = .inbox, .text = @constCast("Ana\nhi") },
    };
    var input: task_state.RunInputRecord = .{ .text = .{ .value = @constCast("Follow the gateway"), .quotes = &quotes } };
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeInput(&writer, text, input, null);
    try std.testing.expectEqualStrings(std.mem.trim(u8, @import("task_view_fixture").quoted_input, "\r\n"), writer.buffered());
    const Sink = struct {
        buffer: std.Io.Writer,
        fn append(self: *@This(), value: []const u8) void {
            self.buffer.writeAll(value) catch unreachable;
        }
    };
    var readable: [256]u8 = undefined;
    var sink: Sink = .{ .buffer = std.Io.Writer.fixed(&readable) };
    appendReadableInput(&input, &sink);
    try std.testing.expectEqualStrings("Follow the gateway", sink.buffer.buffered());
    input.text.quotes = &.{};
    writer = std.Io.Writer.fixed(&storage);
    try writeInput(&writer, text, input, null);
    try std.testing.expectEqualStrings("{\"kind\":\"text\",\"text\":\"Follow the gateway\",\"redacted\":false}", writer.buffered());
}

test "a Run whose input readiness cannot be observed offers no input box" {
    // The same one-line choice as `inputAction` and `submitInputImpl` make in
    // the Task runtime: no observation is not readiness. Driven here because
    // this caller needs nothing but a Task.
    var execution: task_state.RunExecution = .{};
    execution.run_control = agent.RunControl.testUnreachable(4, 1);
    var runs = [_]?task_state.RunRecord{.{
        .id = 4,
        .generation = 1,
        .execution = &execution,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = @constCast("model"),
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("input") } },
        .commentary_ends = @constCast(&[_]u64{}),
        .tools = @constCast(&[_]?task_state.ToolView{}),
        .terminal_diagnostic = @constCast(""),
        .agent_handoff = .init(.running),
    }};
    var compacts: [0]?task_state.CompactRecord = .{};
    var ui_history: [0]?task_state.UiRecord = .{};
    var task = task_state.Task{
        .durable = .{
            .id = 1,
            .recent_order = 1,
            .execution_generation = 1,
            .execution_protocol = .anthropic_messages,
            .execution_model = @constCast("model"),
            .permission_profile = .approval_required,
            .permission_interaction = .interactive,
            .workspace_id = 1,
            .workspace_root = @constCast("root"),
            .title = @constCast("title"),
            .runs = &runs,
            .compacts = &compacts,
            .ui_history = &ui_history,
        },
        .runtime = .{},
    };
    task.runtime.active_operation = .{ .run = 4 };

    try std.testing.expect(!inputReady(&task));
}

const ExcerptTestText = struct {
    secret: []const u8,

    fn contains(context: *const anyopaque, value: []const u8) bool {
        const self: *const ExcerptTestText = @ptrCast(@alignCast(context));
        return std.mem.indexOf(u8, value, self.secret) != null;
    }

    fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) Error!void {
        std.json.Stringify.encodeJsonString(value, .{}, writer) catch return error.SnapshotTooLarge;
    }

    fn writeOutput(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u64) Error!bool {
        unreachable;
    }

    fn writeParts(_: *const anyopaque, _: *std.Io.Writer, _: []const u8, _: []const u8) Error!bool {
        unreachable;
    }

    fn projection(self: *const ExcerptTestText) TextProjection {
        return .{
            .context = self,
            .contains_sensitive_fn = contains,
            .write_json_fn = write,
            .write_json_output_fn = writeOutput,
            .write_json_parts_fn = writeParts,
        };
    }

    fn excerpt(self: *const ExcerptTestText, storage: []u8, input: task_state.RunInputRecord) ![]const u8 {
        var writer = std.Io.Writer.fixed(storage);
        try writeInputExcerpt(&writer, self.projection(), &input);
        return writer.buffered();
    }
};

test "Product view process tool kinds and in-flight groups match the Renderer fixture" {
    const allocator = std.testing.allocator;
    const fixture = try std.json.parseFromSlice(struct {
        kinds: std.json.Value,
        segment: std.json.Value,
        connectorSegment: std.json.Value,
        connectorTool: std.json.Value,
        stoppedTool: std.json.Value,
        skillTool: std.json.Value,
    }, allocator, @import("task_view_fixture").process_tools, .{});
    defer fixture.deinit();
    var covered = std.EnumSet(ToolKind).initEmpty();
    var cases = fixture.value.kinds.object.iterator();
    while (cases.next()) |entry| {
        const kind = toolKind(entry.key_ptr.*);
        try std.testing.expectEqualStrings(entry.value_ptr.string, @tagName(kind));
        covered.insert(kind);
    }
    try std.testing.expectEqual(std.meta.fields(ToolKind).len, covered.count());

    // A list has no target. The next call names the server being added.
    const list: ToolProjection = .{
        .route_digest = agent.toolRouteDigest("list"),
        .id = @constCast("list"),
        .name = @constCast("ManageMcp"),
        .order = 5,
        .after_output_count = 2,
        .input = @constCast("{\"action\":\"list\"}"),
        .progress = &.{},
        .content = &.{},
        .state = .completed,
    };
    var add = list;
    add.id = @constCast("add");
    add.route_digest = agent.toolRouteDigest("add");
    add.order = 6;
    add.input = @constCast("{\"action\":\"add\",\"name\":\"demo\",\"url\":\"https://example.org/mcp\"}");
    add.state = .running;
    var run: task_state.RunRecord = .{
        .id = 7,
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = @constCast("model"),
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("input") } },
        .commentary_ends = &.{},
        .tools = &.{},
        .terminal_diagnostic = &.{},
    };
    defer run.in_flight.deinit(allocator);
    try run.in_flight.append(allocator, add.route_digest);
    const text: ExcerptTestText = .{ .secret = "fixture-secret" };
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    const count = try writeProcessSegments(&writer, text.projection(), &run, true, &.{ .{ .tool = &list }, .{ .tool = &add } }, &.{}, std.testing.allocator);
    try std.testing.expectEqual(2, count);
    const expected = try std.json.Stringify.valueAlloc(allocator, fixture.value.segment, .{});
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, writer.buffered());

    // Two calls of a connector: one recorded before names were kept, and one
    // whose name comes from its record, not from arguments that were cut.
    var older = list;
    older.name = @constCast("mcp__demo__17111551e07e8814cc0ad6e34dcd3b03");
    var named = add;
    named.name = @constCast("mcp__demo__a3a93d9e801b144047ef6e3d9778488c");
    named.mcp_tool_name = @constCast("qa__stamp");
    named.input = @constCast("{}");
    named.input_truncated = true;
    writer = std.Io.Writer.fixed(&storage);
    _ = try writeProcessSegments(&writer, text.projection(), &run, true, &.{ .{ .tool = &older }, .{ .tool = &named } }, &.{}, std.testing.allocator);
    const connector_segment = try std.json.Stringify.valueAlloc(allocator, fixture.value.connectorSegment, .{});
    defer allocator.free(connector_segment);
    try std.testing.expectEqualStrings(connector_segment, writer.buffered());
    named.input_truncated = false;
    writer = std.Io.Writer.fixed(&storage);
    try writeToolPageEntry(&writer, text.projection(), &named, 3, false);
    const connector_tool = try std.json.Stringify.valueAlloc(allocator, fixture.value.connectorTool, .{});
    defer allocator.free(connector_tool);
    try std.testing.expectEqualStrings(connector_tool, writer.buffered());

    // What a generation stopped with its Run answered, as AgentCore wraps it.
    const video: ToolProjection = .{
        .route_digest = agent.toolRouteDigest("video-1"),
        .id = @constCast("video-1"),
        .name = @constCast("GenerateVideo"),
        .order = 2,
        .after_output_count = 1,
        .input = @constCast("{\"prompt\":\"a paper boat\"}"),
        .progress = &.{},
        .content = @constCast("{\"error\":{\"code\":\"other\",\"category\":\"system_error\",\"detail\":\"{\\\"status\\\":\\\"outcome_unknown\\\"}\",\"recoverable\":true}}"),
        .state = .failed,
        .is_error = true,
    };
    writer = std.Io.Writer.fixed(&storage);
    try writeToolPageEntry(&writer, text.projection(), &video, null, false);
    const stopped_tool = try std.json.Stringify.valueAlloc(allocator, fixture.value.stoppedTool, .{});
    defer allocator.free(stopped_tool);
    try std.testing.expectEqualStrings(stopped_tool, writer.buffered());

    // One left to the Host generated nothing yet; a saved one did.
    for ([_][2][]const u8{
        .{ "{\"status\":\"submitted\",\"message\":\"\"}", "\"completed\":{}" },
        .{ "{\"status\":\"saved\",\"path\":\"generated-videos/a.mp4\"}", "\"completed\":{\"generate_video\":1}" },
    }) |case| {
        var made = video;
        made.content = @constCast(case[0]);
        made.state = .completed;
        made.is_error = false;
        writer = std.Io.Writer.fixed(&storage);
        _ = try writeProcessSegments(&writer, text.projection(), &run, false, &.{.{ .tool = &made }}, &.{}, allocator);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), case[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"tools\":{\"generate_video\":1}") != null);
    }

    // A single call names the same Skill in the live step, group and record.
    var skill: ToolProjection = .{
        .route_digest = agent.toolRouteDigest("skill-1"),
        .id = @constCast("skill-1"),
        .name = @constCast("Skill"),
        .order = 1,
        .after_output_count = 0,
        .input = @constCast("{\"name\":\"frontend-design\",\"values\":[\"argument\"]}"),
        .progress = &.{},
        .content = @constCast("Skill contents"),
        .state = .completed,
    };
    writer = std.Io.Writer.fixed(&storage);
    try writeToolPageEntry(&writer, text.projection(), &skill, null, false);
    const skill_tool = try std.json.Stringify.valueAlloc(allocator, fixture.value.skillTool, .{});
    defer allocator.free(skill_tool);
    try std.testing.expectEqualStrings(skill_tool, writer.buffered());

    skill.state = .running;
    run.in_flight.clearRetainingCapacity();
    try run.in_flight.append(allocator, skill.route_digest);
    writer = std.Io.Writer.fixed(&storage);
    _ = try writeProcessSegments(&writer, text.projection(), &run, true, &.{.{ .tool = &skill }}, &.{}, allocator);
    try std.testing.expectEqual(2, std.mem.count(u8, writer.buffered(), "\"target\":\"frontend-design\""));
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "argument") == null);

    skill.input_truncated = true;
    writer = std.Io.Writer.fixed(&storage);
    try writeToolPageEntry(&writer, text.projection(), &skill, null, false);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"presentation\":null") != null);
    skill.input_truncated = false;
    skill.input = @constCast("{\"name\":\"fixture-\\u0073ecret\"}");
    writer = std.Io.Writer.fixed(&storage);
    try writeToolPageEntry(&writer, text.projection(), &skill, null, false);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"target\":\"***\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "fixture-") == null);
}

test "file links leave out paths holding a known credential, so no two read the same" {
    // Stored paths can still hold a credential the projection knows; once it
    // is hidden, two different paths would reach the Renderer as one.
    const Paths = struct {
        fn of(root: []const u8, _: task_state.FileReferenceLocatorKind, locator: []const u8, _: []u8) ?[]const u8 {
            return if (std.mem.eql(u8, root, "/workspace")) locator else null;
        }
    };
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    var refs: [4][1]?task_state.FileReferenceView = undefined;
    var tools: [4]?task_state.ToolView = undefined;
    for ([_][]const u8{ "src/plain.txt", "src/alpha-sk-known-secret.txt", "src/omega-sk-known-secret.txt", "sk-known-secret/name.txt" }, 0..) |path, index| {
        refs[index] = .{.{
            .id = @constCast(if (index == 3) "name" else path),
            .title = @constCast("file"),
            // The last shows by its name alone, which holds none.
            .display_path = @constCast(if (index == 3) "name.txt" else path),
            .kind = @constCast("read"),
            .locator_kind = .workspace_path,
            .locator = @constCast(path),
        }};
        tools[index] = .{
            .route_digest = agent.toolRouteDigest(path),
            .id = @constCast("tool"),
            .name = @constCast("Read"),
            .order = index + 1,
            .input = @constCast(""),
            .progress = @constCast(""),
            .content = @constCast(""),
            .state = .completed,
            .file_refs = &refs[index],
        };
    }
    var run: task_state.RunRecord = .{
        .id = 4,
        .generation = 1,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = @constCast("model"),
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("input") } },
        .commentary_ends = @constCast(&[_]u64{}),
        .tools = &tools,
        .terminal_diagnostic = @constCast(""),
    };
    var storage: [1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeRunFileReferences(&writer, text.projection(), &run, "/workspace", .{ .scratch = std.testing.allocator, .paths = .{ .path_fn = Paths.of } });
    try std.testing.expectEqualStrings(
        ",\"fileReferences\":{\"links\":[{\"id\":\"name\",\"title\":\"file\",\"displayPath\":\"name.txt\",\"path\":\"\"},{\"id\":\"src/plain.txt\",\"title\":\"file\",\"displayPath\":\"src/plain.txt\",\"path\":\"src/plain.txt\"}],\"linksComplete\":true}",
        writer.buffered(),
    );
}

test "an output is written by its kind and place alone, under the identity of its path's first showing" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    var first = [_]task_state.OutputRecord{
        .{ .id = @splat(1), .locator = @constCast("images/a.png"), .kind = .image, .anchor = .{ .after_output_count = 1, .presentation_order = 7 }, .digest = .{ .size_bytes = 3, .sha256 = @splat(3) } },
        // A delivery recorded before outputs had kinds or places.
        .{ .id = @splat(2), .locator = @constCast("old.docx"), .kind = null, .anchor = null, .digest = .{ .size_bytes = 4, .sha256 = @splat(4) } },
        // Media generated before every output was read.
        .{ .id = @splat(3), .locator = @constCast("clip.mp4"), .kind = .video, .anchor = null, .digest = null },
        .{ .id = @splat(4), .locator = @constCast("sk-known-secret/x.pdf"), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 5, .sha256 = @splat(5) } },
    };
    var second = [_]task_state.OutputRecord{
        .{ .id = @splat(9), .locator = @constCast("images/a.png"), .kind = .image, .anchor = .{ .after_output_count = 0, .presentation_order = 20 }, .digest = .{ .size_bytes = 6, .sha256 = @splat(6) } },
    };
    var runs = [_]?task_state.RunRecord{ testOutputRun(1, &first), testOutputRun(2, &second) };
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;
    task.deletion = .idle;
    var storage: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeRunOutputs(&writer, text.projection(), &task, &runs[1].?, null);
    // The later Run's own place and size, under the path's first identity.
    try std.testing.expectEqualStrings("[{\"id\":\"" ++ "01" ** 16 ++ "\",\"displayPath\":\"images/a.png\",\"kind\":\"image\",\"anchor\":{\"afterOutputCount\":0,\"presentationOrder\":\"20\"},\"sizeBytes\":\"6\",\"contentVersion\":\"0606060606060606\",\"redacted\":false}]", writer.buffered());
    writer = std.Io.Writer.fixed(&storage);
    try writeConversationOutputs(&writer, text.projection(), &task, null);
    const listed = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"kind\":null,\"anchor\":null,\"sizeBytes\":\"4\",\"contentVersion\":\"0404040404040404\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"kind\":\"video\",\"anchor\":null,\"sizeBytes\":null,\"contentVersion\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "\"displayPath\":\"\",\"kind\":\"file\",\"anchor\":null,\"sizeBytes\":\"5\",\"contentVersion\":null,\"redacted\":true") != null);
    // Once per path: the later showing is not listed again.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, listed, "\"runId\""));
    // No output says how it became one.
    try std.testing.expect(std.mem.indexOf(u8, listed, "generated") == null);
}

test "the outputs list shows a path as its latest showing left it, in the place of its first" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    var first = [_]task_state.OutputRecord{
        .{ .id = @splat(1), .locator = @constCast("weekly.md"), .kind = .file, .anchor = .{ .after_output_count = 1, .presentation_order = 7 }, .digest = .{ .size_bytes = 16, .sha256 = @splat(1) } },
        .{ .id = @splat(2), .locator = @constCast("old.png"), .kind = .image, .anchor = null, .digest = null },
        .{ .id = @splat(3), .locator = @constCast("undone.md"), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 3, .sha256 = @splat(3) } },
        .{ .id = @splat(4), .locator = @constCast(""), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 4, .sha256 = @splat(4) }, .redacted = true },
        .{ .id = @splat(5), .locator = @constCast("clip"), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 5, .sha256 = @splat(5) } },
    };
    // An edited message took this turn's place: what it delivered is gone.
    var superseded = [_]task_state.OutputRecord{
        .{ .id = @splat(6), .locator = @constCast("weekly.md"), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 99, .sha256 = @splat(6) } },
        .{ .id = @splat(7), .locator = @constCast("undone.md"), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 98, .sha256 = @splat(7) } },
    };
    var last = [_]task_state.OutputRecord{
        .{ .id = @splat(8), .locator = @constCast("old.png"), .kind = .image, .anchor = .{ .after_output_count = 0, .presentation_order = 2 }, .digest = .{ .size_bytes = 20, .sha256 = @splat(8) } },
        .{ .id = @splat(9), .locator = @constCast("weekly.md"), .kind = .file, .anchor = .{ .after_output_count = 0, .presentation_order = 30 }, .digest = .{ .size_bytes = 34, .sha256 = @splat(9) } },
        .{ .id = @splat(10), .locator = @constCast(""), .kind = .file, .anchor = null, .digest = .{ .size_bytes = 97, .sha256 = @splat(10) }, .redacted = true },
        .{ .id = @splat(11), .locator = @constCast("clip"), .kind = .video, .anchor = null, .digest = null },
    };
    var runs = [_]?task_state.RunRecord{ testOutputRun(1, &first), testOutputRun(2, &superseded), testOutputRun(3, &last) };
    runs[1].?.superseded_by_run_id = 3;
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;
    task.deletion = .idle;
    var storage: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeConversationOutputs(&writer, text.projection(), &task, null);
    try std.testing.expectEqualStrings(",\"conversationOutputs\":[" ++
        "{\"id\":\"" ++ "01" ** 16 ++ "\",\"runId\":\"1\",\"displayPath\":\"weekly.md\",\"kind\":\"file\",\"anchor\":{\"afterOutputCount\":1,\"presentationOrder\":\"7\"},\"sizeBytes\":\"34\",\"contentVersion\":\"0909090909090909\",\"redacted\":false}," ++
        "{\"id\":\"" ++ "02" ** 16 ++ "\",\"runId\":\"1\",\"displayPath\":\"old.png\",\"kind\":\"image\",\"anchor\":null,\"sizeBytes\":\"20\",\"contentVersion\":\"0808080808080808\",\"redacted\":false}," ++
        "{\"id\":\"" ++ "03" ** 16 ++ "\",\"runId\":\"1\",\"displayPath\":\"undone.md\",\"kind\":\"file\",\"anchor\":null,\"sizeBytes\":\"3\",\"contentVersion\":\"0303030303030303\",\"redacted\":false}," ++
        // A record whose path is gone is its own showing.
        "{\"id\":\"" ++ "04" ** 16 ++ "\",\"runId\":\"1\",\"displayPath\":\"\",\"kind\":\"file\",\"anchor\":null,\"sizeBytes\":\"4\",\"contentVersion\":null,\"redacted\":true}," ++
        // Kind and content are of one record: only media may have none.
        "{\"id\":\"" ++ "05" ** 16 ++ "\",\"runId\":\"1\",\"displayPath\":\"clip\",\"kind\":\"video\",\"anchor\":null,\"sizeBytes\":null,\"contentVersion\":null,\"redacted\":false}," ++
        "{\"id\":\"" ++ "0a" ** 16 ++ "\",\"runId\":\"3\",\"displayPath\":\"\",\"kind\":\"file\",\"anchor\":null,\"sizeBytes\":\"97\",\"contentVersion\":null,\"redacted\":true}]", writer.buffered());
}

test "an output's content version follows its bytes, not their number" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    const held: [32]u8 = [_]u8{ 0x00, 0x1f, 0xab, 0xcd, 0xef, 0x10, 0x20, 0x3a } ++ @as([24]u8, @splat(0xff));
    var first = [_]task_state.OutputRecord{
        .{ .id = @splat(1), .locator = @constCast("chart.png"), .kind = .image, .anchor = .{ .after_output_count = 1, .presentation_order = 1 }, .digest = .{ .size_bytes = 42, .sha256 = @splat(1) } },
    };
    var second = [_]task_state.OutputRecord{
        .{ .id = @splat(2), .locator = @constCast("chart.png"), .kind = .image, .anchor = .{ .after_output_count = 1, .presentation_order = 2 }, .digest = .{ .size_bytes = 42, .sha256 = held } },
    };
    var runs = [_]?task_state.RunRecord{ testOutputRun(1, &first), testOutputRun(2, &second) };
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;
    task.deletion = .idle;
    var storage: [2048]u8 = undefined;
    // Each Run says what it delivered; the list has the latest one.
    var writer = std.Io.Writer.fixed(&storage);
    try writeRunOutputs(&writer, text.projection(), &task, &runs[0].?, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"sizeBytes\":\"42\",\"contentVersion\":\"0101010101010101\"") != null);
    writer = std.Io.Writer.fixed(&storage);
    try writeRunOutputs(&writer, text.projection(), &task, &runs[1].?, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"sizeBytes\":\"42\",\"contentVersion\":\"001fabcdef10203a\"") != null);
    writer = std.Io.Writer.fixed(&storage);
    try writeConversationOutputs(&writer, text.projection(), &task, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"sizeBytes\":\"42\",\"contentVersion\":\"001fabcdef10203a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "ffff") == null);
    // Shown again as it was: a new place, the same content.
    second[0].digest = first[0].digest;
    writer = std.Io.Writer.fixed(&storage);
    try writeConversationOutputs(&writer, text.projection(), &task, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"contentVersion\":\"0101010101010101\"") != null);
}

test "a reply gives each path the content its Run left there" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    // Up to 0.3.9 a Run kept a record for each time it showed a path.
    var first = [_]task_state.OutputRecord{
        .{ .id = @splat(1), .locator = @constCast("chart"), .kind = .file, .anchor = .{ .after_output_count = 1, .presentation_order = 7 }, .digest = .{ .size_bytes = 1, .sha256 = @splat(1) } },
        .{ .id = @splat(2), .locator = @constCast("chart"), .kind = .image, .anchor = .{ .after_output_count = 2, .presentation_order = 9 }, .digest = .{ .size_bytes = 2, .sha256 = @splat(2) } },
    };
    var runs = [_]?task_state.RunRecord{ testOutputRun(1, &first), testOutputRun(2, &.{}) };
    var task: task_state.Task = undefined;
    task.durable.runs = &runs;
    task.deletion = .idle;
    var storage: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try writeRunOutputs(&writer, text.projection(), &task, &runs[0].?, null);
    const shown_last = "\"kind\":\"image\",\"anchor\":{\"afterOutputCount\":1,\"presentationOrder\":\"7\"},\"sizeBytes\":\"2\",\"contentVersion\":\"0202020202020202\"";
    try std.testing.expectEqualStrings("[{\"id\":\"" ++ "01" ** 16 ++ "\",\"displayPath\":\"chart\"," ++ shown_last ++ ",\"redacted\":false}]", writer.buffered());
    writer = std.Io.Writer.fixed(&storage);
    try writeConversationOutputs(&writer, text.projection(), &task, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), shown_last) != null);

    // Before contents were recorded, a Run said only that it changed a file.
    // Nothing later is known of it, so it is said to hold what is known.
    runs[1].?.updated_outputs = &.{.{ .id = std.fmt.bytesToHex(@as([16]u8, @splat(1)), .lower), .content = null }};
    writer = std.Io.Writer.fixed(&storage);
    try writeRunOutputs(&writer, text.projection(), &task, &runs[1].?, null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"contentVersion\":\"0202020202020202\"") != null);
}

fn testOutputRun(id: u64, outputs: []task_state.OutputRecord) ?task_state.RunRecord {
    return .{
        .id = id,
        .generation = id,
        .execution_generation = 1,
        .execution_protocol = .anthropic_messages,
        .execution_model = @constCast("model"),
        .permission_profile = .approval_required,
        .permission_interaction = .interactive,
        .input = .{ .text = .{ .value = @constCast("input") } },
        .commentary_ends = @constCast(&[_]u64{}),
        .tools = &.{},
        .terminal_diagnostic = @constCast(""),
        .outputs = .fromOwnedSlice(outputs),
    };
}

test "a manifest excerpt is the readable input with whitespace folded" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    var storage: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "\"Fix the build \\\"now\\\"\"",
        try text.excerpt(&storage, .{ .text = .{ .value = @constCast("  Fix\tthe\r\n\n build  \"now\"  ") } }),
    );
    var arguments = [_][]u8{ @constCast("a  b"), @constCast("") };
    try std.testing.expectEqualStrings("\"/review a b\"", try text.excerpt(&storage, .{ .skill = .{
        .skill_id = @constCast("skill"),
        .catalog_revision = @constCast("1"),
        .invocation_name = @constCast("review"),
        .display_name = @constCast("Review"),
        .argument_values = &arguments,
    } }));
    try std.testing.expectEqualStrings("\"/review\"", try text.excerpt(&storage, .{ .skill = .{
        .skill_id = @constCast("skill"),
        .catalog_revision = @constCast("1"),
        .invocation_name = @constCast("review"),
        .display_name = @constCast("Review"),
        .argument_values = @constCast(&[_][]u8{}),
    } }));
    var attachments = [_]task_state.AttachmentRecord{
        .{ .kind = .image, .format = .png, .display_name = @constCast("截图.png"), .size_bytes = 1 },
        .{ .kind = .file, .format = null, .display_name = @constCast("报告.pdf"), .size_bytes = 1 },
    };
    try std.testing.expectEqualStrings("\"截图.png 报告.pdf\"", try text.excerpt(&storage, .{ .multimodal = .{ .text = null, .attachments = &attachments } }));
    try std.testing.expectEqualStrings("\"看这两个 截图.png 报告.pdf\"", try text.excerpt(&storage, .{ .multimodal = .{ .text = @constCast("看这两个\n"), .attachments = &attachments } }));
}

test "a manifest excerpt is cut on a code point boundary within its byte bound" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    var storage: [512]u8 = undefined;
    // One ASCII byte then three-byte characters: the 180th byte falls inside
    // the 60th character, which must be dropped whole.
    var source: [1 + 3 * 61]u8 = undefined;
    source[0] = 'a';
    for (0..61) |index| @memcpy(source[1 + 3 * index ..][0..3], "汉");
    const cut = try text.excerpt(&storage, .{ .text = .{ .value = &source } });
    try std.testing.expectEqual(@as(usize, 2 + 1 + 3 * 59), cut.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut[1 .. cut.len - 1]));
    // Exactly the bound fits whole and is not treated as cut.
    const exact = try text.excerpt(&storage, .{ .text = .{ .value = source[1 .. 1 + 3 * 60] } });
    try std.testing.expectEqual(@as(usize, 2 + run_excerpt_max_bytes), exact.len);
    // A folded space that lands on the bound is not left trailing.
    var spaced: [run_excerpt_max_bytes + 4]u8 = undefined;
    @memset(spaced[0 .. run_excerpt_max_bytes - 1], 'a');
    @memcpy(spaced[run_excerpt_max_bytes - 1 ..], "   bc");
    const trimmed = try text.excerpt(&storage, .{ .text = .{ .value = &spaced } });
    try std.testing.expectEqual(@as(usize, 2 + run_excerpt_max_bytes - 1), trimmed.len);
}

test "a manifest excerpt is withheld for a redacted input or a known credential anywhere in it" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    var storage: [512]u8 = undefined;
    try std.testing.expectEqualStrings("null", try text.excerpt(&storage, .{ .text = .{ .value = @constCast("plain"), .redacted = true } }));
    // The credential sits beyond the excerpt bound: the check covers the
    // whole input, not just what would be shown.
    var long: [run_excerpt_max_bytes + 32]u8 = undefined;
    @memset(&long, 'x');
    @memcpy(long[run_excerpt_max_bytes - 4 ..][0..15], "sk-known-secret");
    try std.testing.expectEqualStrings("null", try text.excerpt(&storage, .{ .text = .{ .value = &long } }));
    var attachments = [_]task_state.AttachmentRecord{
        .{ .kind = .file, .format = null, .display_name = @constCast("sk-known-secret.txt"), .size_bytes = 1 },
    };
    try std.testing.expectEqualStrings("null", try text.excerpt(&storage, .{ .multimodal = .{ .text = @constCast("see"), .attachments = &attachments } }));
    var arguments = [_][]u8{@constCast("sk-known-secret")};
    try std.testing.expectEqualStrings("null", try text.excerpt(&storage, .{ .skill = .{
        .skill_id = @constCast("skill"),
        .catalog_revision = @constCast("1"),
        .invocation_name = @constCast("review"),
        .display_name = @constCast("Review"),
        .argument_values = &arguments,
    } }));
}

test "a PresentFiles call and an older DeliverFile call are the same kind of step" {
    try std.testing.expectEqual(ToolKind.deliver_file, toolKind("PresentFiles"));
    try std.testing.expectEqual(ToolKind.deliver_file, toolKind("DeliverFile"));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tool: ToolProjection = .{ .route_digest = @splat(0), .id = @constCast("t"), .order = 1, .name = @constCast("PresentFiles"), .input = @constCast("{\"paths\":[\"report.docx\"]}"), .progress = &.{}, .content = &.{}, .state = .running, .file_refs = null };
    try std.testing.expectEqualStrings("report.docx", runningTarget(&tool, arena.allocator()).?);
    tool.input = @constCast("{\"paths\":[\"report.docx\",\"chart.png\"]}");
    try std.testing.expectEqual(@as(?[]const u8, null), runningTarget(&tool, arena.allocator()));
    tool.name = @constCast("DeliverFile");
    tool.input = @constCast("{\"path\":\"report.docx\"}");
    try std.testing.expectEqualStrings("report.docx", runningTarget(&tool, arena.allocator()).?);
}

test "writeTerminal projects Host-decided connection guidance and collapseDetails without persisting feedback" {
    const text: ExcerptTestText = .{ .secret = "sk-known-secret" };
    const Case = struct {
        source: ?task_state.RunModelError.Source,
        category: agent.ModelError.Category,
        http_status: ?u16 = null,
        code: ?[]const u8 = null,
        expected_feedback: []const u8,
    };
    for ([_]Case{
        .{
            .source = .metask,
            .category = .connection,
            .expected_feedback = "\"feedback\":{\"guidance\":\"check_network\",\"reason\":null,\"collapseDetails\":true}",
        },
        .{
            .source = .custom_provider,
            .category = .connection,
            .expected_feedback = "\"feedback\":{\"guidance\":\"check_network_and_endpoint\",\"reason\":null,\"collapseDetails\":true}",
        },
        .{
            .source = null,
            .category = .connection,
            .expected_feedback = "\"feedback\":{\"guidance\":\"check_network\",\"reason\":null,\"collapseDetails\":true}",
        },
        .{
            .source = .metask,
            .category = .stream_interrupted,
            .http_status = 200,
            .expected_feedback = "\"feedback\":{\"guidance\":\"none\",\"reason\":null,\"collapseDetails\":true}",
        },
        .{
            .source = .metask,
            .category = .stream_interrupted,
            .http_status = 200,
            .code = "stream_error",
            .expected_feedback = "\"feedback\":{\"guidance\":\"none\",\"reason\":null}",
        },
        .{
            .source = .metask,
            .category = .connection,
            .http_status = 502,
            .expected_feedback = "\"feedback\":{\"guidance\":\"check_network\",\"reason\":null}",
        },
        .{
            .source = .custom_provider,
            .category = .timeout,
            .http_status = 200,
            .expected_feedback = "\"feedback\":{\"guidance\":\"none\",\"reason\":null,\"collapseDetails\":true}",
        },
        .{
            .source = .custom_provider,
            .category = .timeout,
            .http_status = 504,
            .expected_feedback = "\"feedback\":{\"guidance\":\"none\",\"reason\":null}",
        },
        .{
            .source = .metask,
            .category = .timeout,
            .http_status = 200,
            .code = "timeout_error",
            .expected_feedback = "\"feedback\":{\"guidance\":\"none\",\"reason\":null}",
        },
        .{
            .source = .metask,
            .category = .connection,
            .code = "insufficient_balance",
            .expected_feedback = "\"feedback\":{\"guidance\":\"recharge\",\"reason\":\"metask_insufficient_balance\"}",
        },
    }) |case| {
        var detail: task_state.RunModelError = .{
            .source = case.source,
            .detail = try agent.ModelError.init(.{
                .run_id = 42,
                .category = case.category,
                .code = case.code,
                .message = "transport error",
                .http_status = case.http_status,
                .retry = .retryable,
                .attempts = 2,
            }),
        };
        var run = testOutputRun(7, &.{}).?;
        run.terminal_payload = .{
            .exclude_on_product_terminal = false,
            .phase = .failed,
            .outcome = .failed,
            .cause = .provider_failure,
            .session_disposition_at_completion = .reusable,
            .model_error = &detail,
        };
        run.terminal_publication.store(.published, .release);
        run.event_stream_finalized = true;
        run.projection_content_version = 1;
        var runs = [_]?task_state.RunRecord{run};
        var task: task_state.Task = undefined;
        task.durable.runs = &runs;
        task.deletion = .idle;

        var storage: [2048]u8 = undefined;
        var writer = std.Io.Writer.fixed(&storage);
        try writeTerminal(&writer, text.projection(), &runs[0].?, task_state.productTerminalFacts(&runs[0].?).?);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), case.expected_feedback) != null);

        writer = std.Io.Writer.fixed(&storage);
        try writeRunManifest(&writer, text.projection(), &task);
        try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), case.expected_feedback) != null);
    }
}
