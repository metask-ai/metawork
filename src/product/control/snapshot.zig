//! Product Control's canonical projection (docs/product-architecture.md
//! §1.2): assembling the snapshot the Renderer reads, block by block, and
//! reading it out in steps. Each owner's own encoding stays the owner's; what
//! is here composes them under one revision.

const std = @import("std");
const builtin = @import("builtin");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const Error = control.Error;
const ViewRequest = control.ViewRequest;
const ViewReceiptQuery = control.ViewReceiptQuery;
const SnapshotRead = control.SnapshotRead;
const view_read = @import("view_read.zig");
const view_cache = @import("view_cache.zig");
const models_contract = @import("metawork_product_models_contract");
const product_workspace = @import("metawork_product_workspace");
const WorkspaceSignals = control.WorkspaceSignals;
const ProjectionCredentials = view_read.Credentials;
const task_runtime = product_task;
const product_task = @import("metawork_product_task");

pub fn writeSnapshot(self: *Runtime, output: []u8, request_input: ViewRequest) (Error || error{InvalidViewRequest})!SnapshotRead {
    cancelSnapshot(self);
    errdefer cancelSnapshot(self);
    try request_input.validate();
    if (self.projection_security_epoch == 0 or self.projection_history_epoch == 0 or self.task_runtime.searchRevision() == 0) return error.InvalidViewRequest;
    const storage = snapshotStorage(self);
    const request = try self.snapshot.begin(self.allocator, request_input, self.projection_security_epoch);
    const credentials = self.snapshot.credentialCollector();
    try self.visitOwnerCredentials(credentials, ProjectionCredentials.visit);
    try self.task_runtime.visitExecutionCredentials(credentials, ProjectionCredentials.visit);
    const text = self.snapshot.rootText(storage);
    if (builtin.is_test) self.assembling_snapshot = true;
    defer if (builtin.is_test) {
        self.assembling_snapshot = false;
    };
    for (request.receipts) |query| if (text.contains(query.operation_id)) return error.InvalidViewRequest;
    if (text.contains(request.search_query)) return error.InvalidViewRequest;
    var writer = std.Io.Writer.fixed(output);
    writer.print("{{\"revision\":\"{d}\",\"securityEpoch\":\"{d}\",\"historyEpoch\":\"{d}\",\"scope\":{{\"taskId\":", .{ self.revision, self.projection_security_epoch, self.projection_history_epoch }) catch return error.SnapshotTooLarge;
    if (request.task_id) |id| writer.print("\"{d}\"", .{id}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"beforeRunId\":") catch return error.SnapshotTooLarge;
    if (request.before_run_id) |id| writer.print("\"{d}\"", .{id}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"runLimit\":{d},\"management\":\"{s}\",\"search\":{}", .{ request.run_limit, @tagName(request.management), request.search }) catch return error.SnapshotTooLarge;
    // Query is bounded and copied into this frozen scope; no Bridge borrow survives.
    writer.writeAll(",\"searchQuery\":") catch return error.SnapshotTooLarge;
    try text.writeJson(&writer, request.search_query);
    writer.writeAll(",\"searchCursor\":") catch return error.SnapshotTooLarge;
    try product_task.writeSearchCursor(&writer, request.search_cursor);
    writer.writeAll(",\"receipts\":") catch return error.SnapshotTooLarge;
    try writeViewReceipts(self, &writer, request.receipts, false, &text);
    writer.writeByte('}') catch return error.SnapshotTooLarge;
    // Time-dependent execution fields are sampled even without a new CoreEvent.
    if (request.task_id) |id| if (self.task_runtime.taskHasActiveOperation(id)) {
        self.encoded_views.invalidate(.taskPage);
    };
    if (request.management == .mcp) if (self.mcp) |*mcp|
        if (mcp.admissionExpired() or mcp.catalogObservationExpired()) self.encoded_views.invalidate(.management);
    try self.snapshot.captureBlocks(storage, &writer, request, &text, self, writeViewBlock);
    var tail_storage: [16 * 1024]u8 = undefined;
    var tail_writer = std.Io.Writer.fixed(&tail_storage);
    const tail_text = self.snapshot.tailText(storage);
    tail_writer.writeAll(",\"receipts\":") catch return error.SnapshotTooLarge;
    try writeViewReceipts(self, &tail_writer, request.receipts, true, &tail_text);
    tail_writer.writeByte('}') catch return error.SnapshotTooLarge;
    try self.snapshot.sealTail(storage, tail_writer.buffered());
    return self.snapshot.status();
}

pub fn snapshotStorage(self: *Runtime) view_read.Storage {
    return .{ .allocator = self.allocator, .max_bytes = self.limits.max_snapshot_bytes, .cache = &self.encoded_views };
}

pub fn continueSnapshot(self: *Runtime, read_id: u64, output: []u8) Error!SnapshotRead {
    return self.snapshot.prepareNext(snapshotStorage(self), self.projection_security_epoch, read_id, output);
}

pub fn cancelSnapshotRead(self: *Runtime, read_id: u64) void {
    self.snapshot.cancelId(snapshotStorage(self), read_id);
}

pub fn cancelSnapshot(self: *Runtime) void {
    self.snapshot.cancel(snapshotStorage(self));
}

pub fn writeSnapshotRange(self: *Runtime, read_id: u64, output: []u8, offset: usize, length: usize) Error!void {
    return self.snapshot.writeRange(snapshotStorage(self), self.io, self.projection_security_epoch, read_id, output, offset, length);
}

// guard: control-internal
pub fn writeViewBlock(self: *Runtime, writer: *std.Io.Writer, request: ViewRequest, kind: view_cache.Kind, text: *const view_read.Text) (Error || error{InvalidViewRequest})!void {
    const workspace_context: WorkspaceViewContext = .{ .runtime = self, .text = text };
    switch (kind) {
        .context => {
            try self.writeLiveContextFields(writer, false, text);
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
        .workspaces => product_workspace.writeProjectionList(writer, &self.workspace, workspaceViewProvider(&workspace_context)) catch return error.SnapshotTooLarge,
        .taskIndex => {
            writer.writeByte('[') catch return error.SnapshotTooLarge;
            try self.task_runtime.writeSummaryList(writer, self.taskRuntimeProjectionEffects(text).text);
            writer.writeByte(']') catch return error.SnapshotTooLarge;
        },
        .taskPage => {
            if (request.task_id) |id| {
                var effects = self.taskRuntimeProjectionEffects(text);
                effects.turn_start = self.turnStartProjection(id);
                try self.task_runtime.writeProjectionPage(writer, effects, id, null, request.run_limit);
            } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        },
        .historyPage => {
            if (request.before_run_id) |cursor| {
                var effects = self.taskRuntimeProjectionEffects(text);
                effects.turn_start = self.turnStartProjection(request.task_id.?);
                try self.task_runtime.writeHistoryPage(writer, effects, request.task_id.?, cursor, request.run_limit);
            } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        },
        .management => {
            writer.print("{{\"kind\":\"{s}\",\"value\":", .{@tagName(request.management)}) catch return error.SnapshotTooLarge;
            switch (request.management) {
                .none => writer.writeAll("null") catch return error.SnapshotTooLarge,
                .skills => try self.writeSkillManagement(writer, text, null),
                .mcp => try self.writeMcpProjection(writer, text),
                .schedules => {
                    const authority = self.scheduleAuthority();
                    self.schedule.writeProjection(writer, .{ .context = text, .write_json_fn = view_read.Text.writeCallback }, authority.binding(), self.scheduleTaskEffects()) catch return error.SnapshotTooLarge;
                },
            }
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
        .searchIndex => {
            if (request.search) {
                try self.task_runtime.writeSearchProjection(writer, self.taskRuntimeProjectionEffects(text).text, request.search_query, request.search_cursor, self.task_runtime.searchRevision(), self.projection_security_epoch);
            } else writer.writeAll("null") catch return error.SnapshotTooLarge;
        },
    }
}

pub fn writeViewReceipts(self: *const Runtime, writer: *std.Io.Writer, queries: []const ViewReceiptQuery, results: bool, text: *const view_read.Text) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    for (queries, 0..) |query, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        writer.print("{{\"taskId\":\"{d}\",\"operationId\":", .{query.task_id}) catch return error.SnapshotTooLarge;
        try text.writeJson(writer, query.operation_id);
        if (results) writer.print(",\"observed\":{}", .{self.task_runtime.hasInputReceipt(query.task_id, query.operation_id)}) catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

pub fn writeAutomaticWorkspaceRootConfiguration(
    self: *const Runtime,
    writer: *std.Io.Writer,
    text: *const view_read.Text,
) Error!void {
    const view = self.automaticWorkspaceRootConfiguration();
    const redacted = if (view.canonical_root) |root|
        text.contains(root)
    else
        false;
    writer.print(
        "{{\"generation\":\"{d}\",\"mode\":",
        .{view.generation},
    ) catch return error.SnapshotTooLarge;
    if (view.mode) |mode|
        writer.print("\"{s}\"", .{@tagName(mode)}) catch
            return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"canonicalRoot\":") catch
        return error.SnapshotTooLarge;
    if (view.canonical_root) |root|
        try text.writeJson(writer, root)
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"health\":\"{s}\",\"redacted\":{},\"canChoose\":{},\"canReset\":{},\"canRetry\":{}}}", .{
        @tagName(view.health),
        redacted,
        view.can_choose,
        view.can_reset,
        view.can_retry,
    }) catch return error.SnapshotTooLarge;
}

/// What there is to say of the shared directory: to a Task in it, and where new
/// ones are shared or why they are not. Each is left out unless there is
/// something, and never both of the last two. A path with a credential in it, or
/// a very long one, is not told; the rest is.
pub fn writeSharedFolder(self: *const Runtime, writer: *std.Io.Writer, text: *const view_read.Text) Error!void {
    const port = self.sharing_port orelse return;
    if (port.folder != .usable) writer.print(",\"sharedFolder\":\"{t}\"", .{port.folder}) catch return error.SnapshotTooLarge;
    if (self.newTasksNotShared()) |not_shared| {
        writer.print(",\"newTasksNotShared\":{{\"reason\":\"{t}\",\"path\":", .{not_shared.reason}) catch return error.SnapshotTooLarge;
        return writeSharedPath(writer, text, not_shared.path orelse "");
    }
    const shared_in = self.newTasksSharedIn() orelse return;
    writer.writeAll(",\"newTasksShared\":{\"path\":") catch return error.SnapshotTooLarge;
    return writeSharedPath(writer, text, shared_in);
}

/// The path, or null, and the end of the object it is the last field of.
fn writeSharedPath(writer: *std.Io.Writer, text: *const view_read.Text, path: []const u8) Error!void {
    var encoded: [product_task.max_shared_path_bytes]u8 = undefined;
    var measured: std.Io.Writer = .fixed(&encoded);
    const fits = if (std.json.Stringify.value(path, .{}, &measured)) |_| true else |_| false;
    if (path.len != 0 and fits and !text.contains(path))
        try text.writeJson(writer, path)
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeByte('}') catch return error.SnapshotTooLarge;
}

pub fn writeModelMetadata(writer: *std.Io.Writer, metadata: models_contract.ModelMetadata) Error!void {
    var input_buffer: [20]u8 = undefined;
    var output_buffer: [20]u8 = undefined;
    const input: ?[]const u8 = if (metadata.max_input_tokens) |limit|
        std.fmt.bufPrint(&input_buffer, "{d}", .{limit}) catch unreachable
    else
        null;
    const output: ?[]const u8 = if (metadata.max_output_tokens) |limit|
        std.fmt.bufPrint(&output_buffer, "{d}", .{limit}) catch unreachable
    else
        null;
    const caps = metadata.capabilities;
    std.json.Stringify.value(.{
        .maxInputTokens = input,
        .maxOutputTokens = output,
        .capabilities = .{
            .textInput = caps.text_input,
            .audioInput = caps.audio_input,
            .videoInput = caps.video_input,
            .output = caps.output,
            .imageInput = caps.image_input,
            .pdfInput = caps.pdf_input,
            .batch = caps.batch,
            .citations = caps.citations,
            .codeExecution = caps.code_execution,
            .structuredOutputs = caps.structured_outputs,
            .thinking = caps.thinking,
            .effort = caps.effort,
            .contextManagement = .{
                .supported = caps.context_management.supported,
                .clearThinking20251015 = caps.context_management.clear_thinking_20251015,
                .clearToolUses20250919 = caps.context_management.clear_tool_uses_20250919,
                .compact20260112 = caps.context_management.compact_20260112,
            },
        },
    }, .{}, writer) catch return error.SnapshotTooLarge;
}

pub fn writeAccount(
    self: *Runtime,
    writer: *std.Io.Writer,
    text: *const view_read.Text,
) Error!void {
    const view = self.accountView();
    const actions = view.actions;
    writer.print(
        "{{\"state\":\"{s}\",\"actions\":{{\"cancel\":{},\"retry\":{},\"login\":{},\"logout\":{},\"clear\":{}}},\"unreachable\":{},\"attempt\":",
        .{ @tagName(view.state), actions.cancel, actions.retry, actions.login, actions.logout, actions.clear, view.cannot_reach },
    ) catch return error.SnapshotTooLarge;
    if (view.attempt) |attempt| {
        writer.print("{{\"id\":\"{d}\",\"action\":\"{s}\",\"outcome\":", .{ attempt.id, @tagName(attempt.action) }) catch
            return error.SnapshotTooLarge;
        if (attempt.outcome) |outcome|
            writer.print("\"{s}\"", .{@tagName(outcome)}) catch return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.print(",\"errorCode\":\"{s}\",\"safeDiagnostic\":", .{@tagName(attempt.error_code)}) catch
            return error.SnapshotTooLarge;
        try text.writeJson(writer, attempt.safe_diagnostic);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"accountId\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, view.account_id);
    writer.writeAll(",\"displayName\":") catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, view.display_name);
    writer.writeAll(",\"emailHint\":") catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, view.email_hint);
    writer.writeAll(",\"phoneHint\":") catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, view.phone_hint);
    writer.print(",\"errorCode\":\"{s}\",\"safeDiagnostic\":", .{
        @tagName(view.error_code),
    }) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, view.safe_diagnostic);
    const summary = view.summary;
    writer.print(",\"summary\":{{\"operation\":\"{s}\",\"usageEligibility\":\"{s}\",\"history\":{{\"availability\":\"{s}\",\"startDate\":", .{
        @tagName(summary.operation),
        @tagName(summary.usage_eligibility),
        @tagName(summary.history.availability),
    }) catch return error.SnapshotTooLarge;
    try writeNullableProjectedJsonValue(writer, summary.history.start_date, text);
    writer.writeAll(",\"endDate\":") catch return error.SnapshotTooLarge;
    try writeNullableProjectedJsonValue(writer, summary.history.end_date, text);
    writer.writeAll(",\"days\":[") catch return error.SnapshotTooLarge;
    for (summary.history.days, 0..) |day, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        writer.writeAll("{\"date\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.date);
        writer.writeAll(",\"inputTokens\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.input_tokens);
        writer.writeAll(",\"outputTokens\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.output_tokens);
        writer.writeAll(",\"cacheCreationTokens\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.cache_creation_tokens);
        writer.writeAll(",\"cacheReadTokens\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.cache_read_tokens);
        writer.writeAll(",\"totalTokens\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.total_tokens);
        writer.writeAll(",\"actualCostU\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, day.actual_cost_u);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeAll("],\"syncedAt\":") catch return error.SnapshotTooLarge;
    try writeNullableProjectedJsonValue(writer, summary.history.synced_at_unix_ms, text);
    writer.print(",\"errorCode\":\"{s}\",\"safeDiagnostic\":", .{@tagName(summary.history.error_code)}) catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, summary.history.safe_diagnostic);
    writer.writeAll("},\"vipLevel\":") catch return error.SnapshotTooLarge;
    if (summary.vip_level) |level|
        writer.print("{d}}}", .{level}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null}") catch return error.SnapshotTooLarge;
    if (view.avatar_revision) |revision|
        writer.print(",\"avatarRevision\":\"{d}\"}}", .{revision}) catch return error.SnapshotTooLarge
    else
        writer.writeAll(",\"avatarRevision\":null}") catch return error.SnapshotTooLarge;
}

pub fn writeNullableProjectedJsonValue(
    writer: *std.Io.Writer,
    value: []const u8,
    text: *const view_read.Text,
) Error!void {
    if (value.len == 0) {
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    } else {
        try text.writeJson(writer, value);
    }
}

pub fn writeModels(self: *Runtime, writer: *std.Io.Writer, text: *const view_read.Text) Error!void {
    const view = self.modelsView();
    writer.print(
        "{{\"availability\":\"{s}\",\"persistenceHealth\":\"{s}\",\"providers\":[",
        .{ @tagName(view.availability), @tagName(view.persistence_health) },
    ) catch return error.SnapshotTooLarge;
    for (view.providers, 0..) |provider, provider_index| {
        if (provider_index != 0) writer.writeByte(',') catch
            return error.SnapshotTooLarge;
        writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.id);
        writer.writeAll(",\"displayName\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.display_name);
        writer.print(",\"recommended\":{},\"catalogState\":\"{s}\",\"principalRef\":", .{
            provider.recommended,
            @tagName(provider.catalog_state),
        }) catch return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.principal_ref);
        writer.writeAll(",\"models\":") catch return error.SnapshotTooLarge;
        try writeCatalogModels(writer, provider.models, text);
        writer.print(",\"catalogGeneration\":\"{d}\",\"sourceGeneration\":\"{d}\",\"errorCode\":\"{s}\",\"safeDiagnostic\":", .{
            provider.catalog_generation,
            provider.source_generation,
            @tagName(provider.error_code),
        }) catch return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.safe_diagnostic);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeAll("],\"defaultSelection\":") catch return error.SnapshotTooLarge;
    try writeOptionalModelRef(writer, view.default_selection, text);
    writer.writeAll(",\"defaultSelectionDisplayName\":") catch return error.SnapshotTooLarge;
    if (view.default_selection_display_name) |name| {
        try text.writeJson(writer, name);
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"selectionRevision\":\"{d}\",\"operation\":\"{s}\",\"errorCode\":\"{s}\",\"builtinProviderPresets\":[", .{
        view.selection_revision,
        @tagName(view.operation),
        @tagName(view.error_code),
    }) catch return error.SnapshotTooLarge;
    for (view.builtin_provider_presets, 0..) |preset, index| {
        if (index != 0) writer.writeByte(',') catch
            return error.SnapshotTooLarge;
        writer.print("{{\"id\":\"{s}\",\"displayName\":", .{@tagName(preset.id)}) catch
            return error.SnapshotTooLarge;
        try text.writeJson(writer, preset.display_name);
        writer.print(",\"protocol\":\"{s}\",\"defaultBaseUrl\":", .{@tagName(preset.protocol)}) catch
            return error.SnapshotTooLarge;
        try text.writeJson(writer, preset.default_base_url);
        writer.writeAll(",\"apiKeyUrl\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, preset.api_key_url);
        writer.writeAll(",\"documentationUrl\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, preset.documentation_url);
        writer.writeAll(",\"modelIds\":[") catch return error.SnapshotTooLarge;
        for (preset.model_ids, 0..) |model_id, model_index| {
            if (model_index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
            try text.writeJson(writer, model_id);
        }
        writer.writeByte(']') catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeAll("],\"customProviders\":[") catch return error.SnapshotTooLarge;
    try writeCustomProviders(writer, view.custom_providers, text);
    writer.writeAll("]}") catch return error.SnapshotTooLarge;
}

pub fn writeOptionalModelRef(
    writer: *std.Io.Writer,
    value: ?models_contract.ModelRef,
    text: *const view_read.Text,
) Error!void {
    if (value) |model_ref| {
        writer.writeAll("{\"sourceId\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, model_ref.source_id);
        writer.writeAll(",\"modelId\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, model_ref.model_id);
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    } else writer.writeAll("null") catch return error.SnapshotTooLarge;
}

pub fn writeCatalogModels(writer: *std.Io.Writer, models: []const models_contract.ModelView, text: *const view_read.Text) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    for (models, 0..) |model, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, model.id);
        writer.writeAll(",\"displayName\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, model.display_name);
        writer.writeAll(",\"metadata\":") catch return error.SnapshotTooLarge;
        try writeModelMetadata(writer, model.metadata);
        writer.print(",\"metadataProvenance\":\"{s}\",\"reasoningEffort\":", .{@tagName(model.metadata_provenance)}) catch return error.SnapshotTooLarge;
        writeReasoningEffort(writer, model.reasoning_effort) catch return error.SnapshotTooLarge;
        writer.writeAll(",\"vipLock\":") catch return error.SnapshotTooLarge;
        writeVipLock(writer, model.vip_lock) catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

pub fn writeReasoningEffort(writer: *std.Io.Writer, value: ?models_contract.ReasoningEffortView) std.Io.Writer.Error!void {
    const view = value orelse return writer.writeAll("null");
    try writer.writeAll("{\"efforts\":[");
    for (view.efforts, 0..) |effort, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print("\"{s}\"", .{@tagName(effort)});
    }
    try writer.print("],\"selected\":\"{s}\"}}", .{@tagName(view.selected)});
}

fn writeVipLock(writer: *std.Io.Writer, value: ?models_contract.VipLock) std.Io.Writer.Error!void {
    const lock = value orelse return writer.writeAll("null");
    if (lock.min_level) |level| try writer.print("{{\"minLevel\":{d}}}", .{level}) else try writer.writeAll("{\"minLevel\":null}");
}

pub fn writeCustomProviders(
    writer: *std.Io.Writer,
    providers: []const models_contract.CustomProviderView,
    text: *const view_read.Text,
) Error!void {
    for (providers, 0..) |provider, index| {
        if (index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
        writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.id);
        writer.writeAll(",\"builtinProviderId\":") catch return error.SnapshotTooLarge;
        if (provider.builtin_provider_id) |provider_id|
            writer.print("\"{s}\"", .{@tagName(provider_id)}) catch
                return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"displayName\":") catch return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.display_name);
        writer.print(",\"protocol\":\"{s}\",\"normalizedBaseUrl\":", .{@tagName(provider.protocol)}) catch
            return error.SnapshotTooLarge;
        try text.writeJson(writer, provider.normalized_base_url);
        writer.print(",\"state\":\"{s}\",\"credentialStatus\":\"{s}\",\"enabled\":{},\"providerRevision\":\"{d}\",\"sourceGeneration\":\"{d}\",\"catalogGeneration\":\"{d}\",\"models\":[", .{
            @tagName(provider.state),
            @tagName(provider.credential_status),
            provider.enabled,
            provider.provider_revision,
            provider.source_generation,
            provider.catalog_generation,
        }) catch return error.SnapshotTooLarge;
        for (provider.models, 0..) |model, model_index| {
            if (model_index != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
            writer.writeAll("{\"id\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, model.id);
            writer.writeAll(",\"displayName\":") catch return error.SnapshotTooLarge;
            try text.writeJson(writer, model.display_name);
            writer.writeAll(",\"metadata\":") catch return error.SnapshotTooLarge;
            try writeModelMetadata(writer, model.metadata);
            writer.print(",\"metadataProvenance\":\"{s}\",\"testStatus\":\"{s}\",\"ready\":{}", .{
                @tagName(model.metadata_provenance),
                @tagName(model.test_status),
                model.ready,
            }) catch return error.SnapshotTooLarge;
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        }
        writer.writeAll("]}") catch return error.SnapshotTooLarge;
    }
}

pub fn writeNewTaskAdmission(self: *Runtime, writer: *std.Io.Writer) Error!void {
    const value = self.newTaskAdmissionView();
    writer.print("{{\"available\":{},\"reason\":\"{s}\",\"metask\":\"{s}\"}}", .{ value.available, @tagName(value.reason), @tagName(value.metask) }) catch return error.SnapshotTooLarge;
}

pub const WorkspaceViewContext = struct {
    runtime: *const Runtime,
    text: *const view_read.Text,
};

pub fn workspaceViewSignals(
    context: *const anyopaque,
    workspace_id: u64,
) WorkspaceSignals {
    const view: *const WorkspaceViewContext = @ptrCast(@alignCast(context));
    const facts = view.runtime.task_runtime.workspaceSignals(workspace_id);
    return .{
        .running = facts.running,
        .attention = facts.attention,
        .failed_or_interrupted = facts.failed_or_interrupted,
    };
}

pub fn workspaceViewContainsSensitive(
    context: *const anyopaque,
    value: []const u8,
) bool {
    const view: *const WorkspaceViewContext = @ptrCast(@alignCast(context));
    return view.text.contains(value);
}

pub fn workspaceViewWriteJson(
    context: *const anyopaque,
    writer: *std.Io.Writer,
    value: []const u8,
) product_workspace.ViewError!void {
    const view: *const WorkspaceViewContext = @ptrCast(@alignCast(context));
    view.text.writeJson(writer, value) catch
        return error.SnapshotTooLarge;
}

pub fn workspaceViewProvider(context: *const WorkspaceViewContext) product_workspace.ViewProvider {
    return .{
        .context = context,
        .signals_fn = workspaceViewSignals,
        .contains_sensitive_fn = workspaceViewContainsSensitive,
        .write_json_fn = workspaceViewWriteJson,
    };
}
