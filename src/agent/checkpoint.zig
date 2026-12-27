//! Operation-specific AgentCore checkpoint consumption.
//!
//! This module owns the official ABI mapping and streaming callback contract.
//! It never owns filesystem paths or external persistence policy.

const std = @import("std");
const sdk = @import("metask_agentcore");
const wire = sdk.types;

pub const Limits = struct {
    hard_bytes: u64,
    max_section_bytes: u64,
    max_string_bytes: u64,
    max_messages: u64,
    max_blocks_per_message: u64,
    chunk_bytes: u32,
};

pub const SinkWriteResult = enum {
    ok,
    cancelled,
    io_failed,
    contract_failed,
};

pub const Sink = struct {
    context: ?*anyopaque,
    write_fn: *const fn (?*anyopaque, []const u8) SinkWriteResult,
};

pub const Stage = enum {
    checkpoint_export,
    describe,
};

pub const FailureReason = enum {
    invalid_argument,
    out_of_memory,
    resource_limit,
    busy,
    core_error,
    invalid_state,
    cancelled,
    io_failed,
    host_out_of_memory,
    dependency_contract,
};

pub const OperationDisposition = enum {
    reusable,
    poisoned,
};

pub const Failure = struct {
    stage: Stage,
    reason: FailureReason,
    disposition: OperationDisposition,
    /// The saved copy as it was then, where the Session saves one: what a
    /// checkpoint would have told of it.
    saved_version: ?SavedVersion = null,
};

/// From here on a saved Conversation is not gone on with: AgentCore opens none
/// over 128 MiB, and says nothing as it writes one. What lies between is room
/// for a turn. A stretch without a compaction holds at most the 64 MiB of a
/// checkpoint, a fifth to a fourth more as it is written there. That is what
/// was measured, not a bound: whoever crosses it all the same goes on too,
/// since the checkpoint is made from memory and not from the saved copy.
pub const large_copy_bytes: u64 = 48 * 1024 * 1024;

/// AgentCore's name for one version of a saved Conversation. Only compared, but
/// for the length it begins with.
pub const ContentId = struct {
    bytes: [256]u8,
    len: u16,

    pub fn from(text: []const u8) ?ContentId {
        if (text.len == 0 or text.len > 256) return null;
        var self: ContentId = .{ .bytes = @splat(0), .len = @intCast(text.len) };
        @memcpy(self.bytes[0..text.len], text);
        return self;
    }

    pub fn slice(self: *const ContentId) []const u8 {
        return self.bytes[0..self.len];
    }

    /// How long the saved Conversation is. Null where the name does not say it
    /// in the way known here, as that of one never saved.
    pub fn savedBytes(self: *const ContentId) ?u64 {
        const text = self.slice();
        const digits = text[0 .. std.mem.indexOfScalar(u8, text, ':') orelse return null];
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        return std.fmt.parseUnsigned(u64, digits, 10) catch null;
    }
};

/// One version of a saved copy, as the Session that wrote it knows it.
pub const SavedVersion = struct {
    content_id: ContentId,
    /// How many messages it holds.
    count: u64,

    pub fn of(content_id: ?[]const u8, count: u64) ?SavedVersion {
        return .{ .content_id = ContentId.from(content_id orelse return null) orelse return null, .count = count };
    }
};

pub const Export = struct {
    generation: u64,
    total_bytes: u64,
    chunk_count: u64,
    digest: [std.crypto.hash.sha2.Sha256.digest_length]u8,
};

pub const LogicalSessionOrigin = enum {
    fresh,
    restored,
};

pub const SessionLifecycle = enum {
    idle,
    busy,
    poisoned,
};

pub const RestoreHealth = enum {
    complete,
    degraded,
};

pub const DurableBudgetOutcome = enum {
    none,
    budget_required,
    budget_exhausted,
    resource_limit,
};

/// What the Conversation takes up, as Core reads it while the Session is idle:
/// the context the next request carries, estimated from the last usage a
/// provider reported onward.
pub const ContextUsage = struct {
    used_tokens: u64,
    /// The installed model's input window.
    window_tokens: u64,
};

pub const Description = struct {
    allocator: std.mem.Allocator,
    session_id: []u8,
    origin: LogicalSessionOrigin,
    lifecycle: SessionLifecycle,
    registered: bool,
    last_run_id: u64,
    last_compact_id: u64,
    /// The same two as AgentCore counts them. See `Expectation.opened_at`.
    told: OperationIds,
    checkpoint_generation: u64,
    permission_mode: sdk.protocol.PermissionMode,
    policy_generation: u64,
    catalog_generation: u64,
    model: []u8,
    message_count: u64,
    compact_boundary: u64,
    context: ContextUsage,
    skill_catalog_revision: ?[]u8,
    mcp_selection_fingerprint: []u8,
    budget_hard_bytes: u64,
    budget_soft_bytes: u64,
    durable_usage_bytes: u64,
    available_bytes: u64,
    compaction_recommended: bool,
    budget_outcome: DurableBudgetOutcome,
    required_bytes: u64,
    restore_health: RestoreHealth,
    invalidated_skill_authority: u32,
    invalidated_permission_rules: u32,
    invalidated_mcp_bindings: u32,
    /// Which version of the Conversation the saved copy holds, as AgentCore
    /// names it. Null for a Session that saves none.
    content_id: ?[]u8 = null,

    pub fn deinit(self: *Description) void {
        if (self.content_id) |value| self.allocator.free(value);
        self.allocator.free(self.session_id);
        self.allocator.free(self.model);
        if (self.skill_catalog_revision) |value| self.allocator.free(value);
        self.allocator.free(self.mcp_selection_fingerprint);
        self.* = undefined;
    }
};

pub const Expectation = struct {
    checkpoint_generation: u64,
    last_run_id: u64,
    last_compact_id: u64,
    model: []const u8,
    /// Of a saved Session: AgentCore reads the Conversation back from the
    /// shared copy, which names no Run or compaction of this Host, and counts
    /// from none. Zero then stands for whatever was the last one by the time
    /// it was opened, and for nothing later; any other number is what it says.
    /// `null` for a Session where zero means none.
    opened_at: ?OperationIds = null,
    /// What AgentCore named when the checkpoint now restored was exported, by
    /// the Host's record of it: the very same, or it is another.
    told: ?OperationIds = null,
    /// A Run AgentCore admitted and took nothing of its message in, or zero. It
    /// names that one as the last until another is admitted, though the
    /// Conversation ends with the one before (`ModelError.inputRefusal`).
    left_out_run_id: u64 = 0,

    fn names(self: *const Expectation, last_run_id: u64, last_compact_id: u64) bool {
        if (self.told) |told| return told.last_run_id == last_run_id and told.last_compact_id == last_compact_id;
        const opened_at: OperationIds = self.opened_at orelse .{ .last_run_id = 0, .last_compact_id = 0 };
        return same(last_run_id, @max(self.last_run_id, self.left_out_run_id), opened_at.last_run_id) and
            same(last_compact_id, self.last_compact_id, opened_at.last_compact_id);
    }

    fn same(told: u64, expected: u64, opened_at: u64) bool {
        return told == expected or (told == 0 and expected <= opened_at);
    }
};

pub const OperationIds = struct { last_run_id: u64, last_compact_id: u64 };

/// Where the bytes went, and therefore what the caller still has to do.
///
/// It says only what its producer knows. The Session knows it wrote through
/// the sink it was handed and nothing about what that sink was, so
/// `caller_sink` carries no identity -- the committed one does not exist
/// until the caller's own `commit` runs, and a value that asserted it here
/// would be asserting something its producer cannot see.
pub const Placement = union(enum) {
    /// The bytes went into the sink the caller handed in. Whatever happens to
    /// them next is the caller's, as it is today.
    caller_sink,
};

pub const Success = struct {
    checkpoint: Export,
    /// Where `checkpoint`'s bytes are.
    placement: Placement,
    description: Description,
    /// The saved copy has all of it and is too large to be gone on with: this
    /// is an `active` one, for a Session that saves nothing.
    copy_is_large: bool = false,

    pub fn deinit(self: *Success) void {
        self.description.deinit();
        self.* = undefined;
    }
};

pub const Outcome = union(enum) {
    success: Success,
    failure: Failure,

    pub fn deinit(self: *Outcome) void {
        switch (self.*) {
            .success => |*success| success.deinit(),
            .failure => {},
        }
        self.* = undefined;
    }
};

/// What an export reports when the caller's sink refused a chunk. One rule
/// for both places a sink is written: by Core during an export in process,
/// and by the caller's half replaying an export that crossed the link.
pub fn sinkWriteFailure(result: SinkWriteResult) Failure {
    return switch (result) {
        .cancelled => reusableFailure(.checkpoint_export, .cancelled),
        .io_failed => reusableFailure(.checkpoint_export, .io_failed),
        .ok, .contract_failed => dependencyFailure(.checkpoint_export),
    };
}

pub fn validateLimits(limits: Limits) error{InvalidLimits}!void {
    if (limits.hard_bytes == 0 or
        limits.max_section_bytes == 0 or
        limits.max_string_bytes == 0 or
        limits.max_messages == 0 or
        limits.max_blocks_per_message == 0 or
        limits.chunk_bytes == 0 or
        limits.hard_bytes > wire.MAX_CHECKPOINT_BYTES_V1 or
        limits.chunk_bytes > wire.MAX_CHECKPOINT_CHUNK_BYTES_V1 or
        limits.max_section_bytes > limits.hard_bytes or
        limits.max_string_bytes > limits.max_section_bytes or
        limits.chunk_bytes > limits.hard_bytes)
        return error.InvalidLimits;
}

/// How much of the Conversation a checkpoint holds.
pub const Extent = enum {
    /// From the last compaction on, with what came before as its summary.
    active,
    /// Every message, and which version of the saved copy it goes with. Only
    /// this one can be bound to the saved copy again.
    full,
};

pub fn create(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    raw_session: *wire.SessionHandle,
    extent: Extent,
    limits: Limits,
    sink: Sink,
    expected_last_run_id: u64,
    expected_last_compact_id: u64,
    expected_model: []const u8,
    opened_at: ?OperationIds,
    left_out_run_id: u64,
) Outcome {
    validateLimits(limits) catch return .{ .failure = dependencyFailure(.checkpoint_export) };

    const exported = exportCheckpoint(api, raw_session, extent, limits, sink);
    const export_result = switch (exported) {
        .success => |value| value,
        .failure => |failure| return .{ .failure = failure },
    };
    const description = describe(
        allocator,
        api,
        raw_session,
        .{
            .checkpoint_generation = export_result.generation,
            .last_run_id = expected_last_run_id,
            .last_compact_id = expected_last_compact_id,
            .model = expected_model,
            .opened_at = opened_at,
            .left_out_run_id = left_out_run_id,
        },
    );
    return switch (description) {
        .success => |value| .{
            .success = .{
                .checkpoint = export_result,
                // All this half can say: the bytes went through the sink it was
                // handed. Whether that sink was the caller's writer or a stage
                // area belongs to whoever composed it, and is replaced there.
                .placement = .caller_sink,
                .description = value,
            },
        },
        .failure => |failure| .{ .failure = failure },
    };
}

const ExportOutcome = union(enum) {
    success: Export,
    failure: Failure,
};

const LocalSinkFailure = enum {
    none,
    cancelled,
    io_failed,
    contract_failed,
};

const SinkAdapter = struct {
    sink: Sink,
    limits: Limits,
    total_bytes: u64 = 0,
    chunk_count: u64 = 0,
    digest: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    failure: LocalSinkFailure = .none,

    fn write(context: ?*anyopaque, raw_chunk: wire.BytesViewV1) callconv(.c) u32 {
        const self: *SinkAdapter = @ptrCast(@alignCast(context orelse
            return wire.CHECKPOINT_IO_FATAL));
        if (self.failure != .none) {
            self.failure = .contract_failed;
            return wire.CHECKPOINT_IO_FATAL;
        }
        const chunk = sdk.borrowedBytes(raw_chunk) catch {
            self.failure = .contract_failed;
            return wire.CHECKPOINT_IO_FATAL;
        };
        const chunk_len = std.math.cast(u64, chunk.len) orelse {
            self.failure = .contract_failed;
            return wire.CHECKPOINT_IO_FATAL;
        };
        if (chunk_len > self.limits.chunk_bytes or
            chunk_len > self.limits.hard_bytes or
            self.total_bytes > self.limits.hard_bytes - chunk_len or
            self.chunk_count == std.math.maxInt(u64))
        {
            self.failure = .contract_failed;
            return wire.CHECKPOINT_IO_FATAL;
        }
        switch (self.sink.write_fn(self.sink.context, chunk)) {
            .ok => {
                self.total_bytes += chunk_len;
                self.chunk_count += 1;
                self.digest.update(chunk);
                return wire.CHECKPOINT_IO_OK;
            },
            .cancelled => {
                self.failure = .cancelled;
                return wire.CHECKPOINT_IO_FAILED;
            },
            .io_failed => {
                self.failure = .io_failed;
                return wire.CHECKPOINT_IO_FAILED;
            },
            .contract_failed => {
                self.failure = .contract_failed;
                return wire.CHECKPOINT_IO_FATAL;
            },
        }
    }
};

fn exportCheckpoint(
    api: sdk.Api,
    raw_session: *wire.SessionHandle,
    extent: Extent,
    limits: Limits,
    sink: Sink,
) ExportOutcome {
    var adapter = SinkAdapter{ .sink = sink, .limits = limits };
    var raw_limits = std.mem.zeroes(wire.CheckpointLimitsV1);
    raw_limits.struct_size = @sizeOf(wire.CheckpointLimitsV1);
    raw_limits.hard_bytes = limits.hard_bytes;
    raw_limits.max_section_bytes = limits.max_section_bytes;
    raw_limits.max_string_bytes = limits.max_string_bytes;
    raw_limits.max_messages = limits.max_messages;
    raw_limits.max_blocks_per_message = limits.max_blocks_per_message;
    raw_limits.chunk_bytes = limits.chunk_bytes;
    var raw_sink = std.mem.zeroes(wire.CheckpointSinkV1);
    raw_sink.struct_size = @sizeOf(wire.CheckpointSinkV1);
    raw_sink.ctx = &adapter;
    raw_sink.write = SinkAdapter.write;
    var config = std.mem.zeroes(wire.CheckpointExportConfigV1);
    config.struct_size = @sizeOf(wire.CheckpointExportConfigV1);
    config.limits = &raw_limits;
    config.sink = &raw_sink;
    var result = std.mem.zeroes(wire.CheckpointExportResultV1);
    var diagnostic = emptyOwnedBytes();
    const export_fn = switch (extent) {
        .active => api.sessionControl().exportCheckpoint(),
        .full => api.sessionControl().exportState() orelse return .{ .failure = dependencyFailure(.checkpoint_export) },
    };
    const status_code = export_fn(
        raw_session,
        &config,
        &result,
        &diagnostic,
    );
    const diagnostic_valid = validOwnedBytes(diagnostic);
    releaseOwned(api, &diagnostic);
    if (!diagnostic_valid) return .{ .failure = dependencyFailure(.checkpoint_export) };
    const status = sdk.Status.fromCode(status_code) catch
        return .{ .failure = dependencyFailure(.checkpoint_export) };

    if (status == .ok) {
        var observed_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        adapter.digest.final(&observed_digest);
        if (adapter.failure != .none or
            result.struct_size != @sizeOf(wire.CheckpointExportResultV1) or
            result.reserved0 != 0 or
            !allZero(&result.reserved) or
            result.total_bytes != adapter.total_bytes or
            result.chunk_count != adapter.chunk_count or
            result.total_bytes > limits.hard_bytes)
        {
            return .{ .failure = dependencyFailure(.checkpoint_export) };
        }
        return .{
            .success = .{
                .generation = result.checkpoint_generation,
                .total_bytes = result.total_bytes,
                .chunk_count = result.chunk_count,
                // The ABI exposes a fixed-width `digest` field but does not
                // define its algorithm. Checkpoint integrity therefore uses the
                // independently observed SHA-256 of the streamed bytes.
                .digest = observed_digest,
            },
        };
    }

    if (status != .checkpoint_io and adapter.failure != .none)
        return .{ .failure = dependencyFailure(.checkpoint_export) };
    return .{ .failure = switch (status) {
        .invalid_argument => reusableFailure(.checkpoint_export, .invalid_argument),
        .resource_limit => reusableFailure(.checkpoint_export, .resource_limit),
        .busy => reusableFailure(.checkpoint_export, .busy),
        .out_of_memory => poisonedFailure(.checkpoint_export, .out_of_memory),
        .core_error => poisonedFailure(.checkpoint_export, .core_error),
        .invalid_state => poisonedFailure(.checkpoint_export, .invalid_state),
        .checkpoint_io => sinkWriteFailure(switch (adapter.failure) {
            .cancelled => .cancelled,
            .io_failed => .io_failed,
            .none, .contract_failed => .contract_failed,
        }),
        .checkpoint_budget_required,
        .checkpoint_corrupt,
        .checkpoint_unsupported,
        .checkpoint_incompatible,
        .logical_session_conflict,
        .stale_run,
        .too_late,
        .callback_failed,
        .internal_error,
        .skill_catalog_invalid,
        .stale_catalog,
        .skill_not_found,
        .invalid_skill_arguments,
        .skill_policy_violation,
        .skill_unavailable,
        .stale_compact,
        .mcp_not_refreshed,
        .invalid_mcp_selection,
        .skill_catalog_incomplete,
        .image_input_unsupported,
        .image_input_capability_unknown,
        .goal_conflict,
        .config_conflict,
        .message_position_out_of_range,
        .not_user_message,
        .message_position_compacted,
        .checkpoint_superseded,
        .transcript_format_unsupported,
        .session_handoff_in_progress,
        .ok,
        => dependencyFailure(.checkpoint_export),
    } };
}

pub const DescriptionOutcome = union(enum) {
    success: Description,
    failure: Failure,
};

pub fn describe(
    allocator: std.mem.Allocator,
    api: sdk.Api,
    raw_session: *wire.SessionHandle,
    expectation: Expectation,
) DescriptionOutcome {
    var encoded = emptyOwnedBytes();
    var diagnostic = emptyOwnedBytes();
    const status_code = api.sessionControl().describe()(raw_session, &encoded, &diagnostic);
    const diagnostic_valid = validOwnedBytes(diagnostic);
    defer releaseOwned(api, &diagnostic);
    const status = sdk.Status.fromCode(status_code) catch {
        releaseOwned(api, &encoded);
        return .{ .failure = dependencyFailure(.describe) };
    };
    if (!diagnostic_valid) {
        releaseOwned(api, &encoded);
        return .{ .failure = dependencyFailure(.describe) };
    }
    if (status != .ok) {
        const output_is_empty = encoded.ptr == null and encoded.len == 0;
        releaseOwned(api, &encoded);
        if (!output_is_empty) return .{ .failure = dependencyFailure(.describe) };
        return .{ .failure = switch (status) {
            .invalid_argument => reusableFailure(.describe, .invalid_argument),
            .resource_limit => reusableFailure(.describe, .resource_limit),
            .busy => reusableFailure(.describe, .busy),
            .out_of_memory => poisonedFailure(.describe, .out_of_memory),
            .core_error => poisonedFailure(.describe, .core_error),
            .invalid_state => poisonedFailure(.describe, .invalid_state),
            .ok,
            .stale_run,
            .too_late,
            .callback_failed,
            .internal_error,
            .skill_catalog_invalid,
            .stale_catalog,
            .skill_not_found,
            .invalid_skill_arguments,
            .skill_policy_violation,
            .skill_unavailable,
            .stale_compact,
            .checkpoint_budget_required,
            .checkpoint_corrupt,
            .checkpoint_unsupported,
            .checkpoint_incompatible,
            .checkpoint_io,
            .logical_session_conflict,
            .mcp_not_refreshed,
            .invalid_mcp_selection,
            .skill_catalog_incomplete,
            .image_input_unsupported,
            .image_input_capability_unknown,
            .goal_conflict,
            .config_conflict,
            .message_position_out_of_range,
            .not_user_message,
            .message_position_compacted,
            .checkpoint_superseded,
            .transcript_format_unsupported,
            .session_handoff_in_progress,
            => dependencyFailure(.describe),
        } };
    }

    const bytes = sdk.borrowedBytes(.{ .ptr = encoded.ptr, .len = encoded.len }) catch {
        releaseOwned(api, &encoded);
        return .{ .failure = dependencyFailure(.describe) };
    };
    var parsed = sdk.decodeSessionDescription(allocator, bytes) catch {
        releaseOwned(api, &encoded);
        return .{ .failure = dependencyFailure(.describe) };
    };
    defer parsed.deinit();
    const content_id = savedContentId(allocator, bytes) catch |err| {
        releaseOwned(api, &encoded);
        return .{ .failure = if (err == error.OutOfMemory) reusableFailure(.describe, .host_out_of_memory) else dependencyFailure(.describe) };
    };
    var described = false;
    defer if (!described) if (content_id) |text| allocator.free(text);
    releaseOwned(api, &encoded);
    const value = parsed.value;
    if (value.checkpoint_generation != expectation.checkpoint_generation or
        !expectation.names(value.last_run_id, value.last_compact_id) or
        !std.mem.eql(u8, value.model, expectation.model))
    {
        return .{ .failure = dependencyFailure(.describe) };
    }

    const session_id = allocator.dupe(u8, value.session_id) catch
        return .{ .failure = reusableFailure(.describe, .host_out_of_memory) };
    const model = allocator.dupe(u8, value.model) catch {
        allocator.free(session_id);
        return .{ .failure = reusableFailure(.describe, .host_out_of_memory) };
    };
    const skill_catalog_revision = if (value.skill.catalog_revision) |revision|
        allocator.dupe(u8, revision) catch {
            allocator.free(model);
            allocator.free(session_id);
            return .{ .failure = reusableFailure(.describe, .host_out_of_memory) };
        }
    else
        null;
    const mcp_selection_fingerprint = allocator.dupe(
        u8,
        value.mcp.selection_fingerprint,
    ) catch {
        if (skill_catalog_revision) |revision| allocator.free(revision);
        allocator.free(model);
        allocator.free(session_id);
        return .{ .failure = reusableFailure(.describe, .host_out_of_memory) };
    };

    described = true;
    return .{ .success = .{
        .allocator = allocator,
        .content_id = content_id,
        .session_id = session_id,
        .origin = switch (value.origin) {
            .fresh => .fresh,
            .restored => .restored,
        },
        .lifecycle = switch (value.lifecycle) {
            .idle => .idle,
            .busy => .busy,
            .poisoned => .poisoned,
        },
        .registered = value.registered,
        .last_run_id = expectation.last_run_id,
        .last_compact_id = expectation.last_compact_id,
        .told = .{ .last_run_id = value.last_run_id, .last_compact_id = value.last_compact_id },
        .checkpoint_generation = value.checkpoint_generation,
        .permission_mode = value.permission_mode,
        .policy_generation = value.policy_generation,
        .catalog_generation = value.catalog_generation,
        .model = model,
        .message_count = value.conversation.message_count,
        .compact_boundary = value.conversation.compact_boundary,
        .context = .{
            .used_tokens = value.context.estimated_tokens,
            .window_tokens = value.context.window_tokens,
        },
        .skill_catalog_revision = skill_catalog_revision,
        .mcp_selection_fingerprint = mcp_selection_fingerprint,
        .budget_hard_bytes = value.budget.hard_bytes,
        .budget_soft_bytes = value.budget.soft_bytes,
        .durable_usage_bytes = value.budget.durable_usage_bytes,
        .available_bytes = value.budget.available_bytes,
        .compaction_recommended = value.budget.compaction_recommended,
        .budget_outcome = switch (value.budget.last_outcome) {
            .none => .none,
            .budget_required => .budget_required,
            .budget_exhausted => .budget_exhausted,
            .resource_limit => .resource_limit,
        },
        .required_bytes = value.budget.required_bytes,
        .restore_health = switch (value.restore.health) {
            .complete => .complete,
            .degraded => .degraded,
        },
        .invalidated_skill_authority = value.restore.invalidated_skill_authority,
        .invalidated_permission_rules = value.restore.invalidated_permission_rules,
        .invalidated_mcp_bindings = value.restore.invalidated_mcp_bindings,
    } };
}

/// The SDK's typed description leaves out what it says of the saved copy.
fn savedContentId(allocator: std.mem.Allocator, encoded: []const u8) error{ OutOfMemory, Invalid }!?[]u8 {
    const Saved = struct { transcript: ?struct { content_id: ?[]const u8 = null } = null };
    const parsed = std.json.parseFromSlice(Saved, allocator, encoded, .{ .ignore_unknown_fields = true }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Invalid,
    };
    defer parsed.deinit();
    const transcript = parsed.value.transcript orelse return null;
    return try allocator.dupe(u8, transcript.content_id orelse return null);
}

fn reusableFailure(stage: Stage, reason: FailureReason) Failure {
    return .{ .stage = stage, .reason = reason, .disposition = .reusable };
}

fn poisonedFailure(stage: Stage, reason: FailureReason) Failure {
    return .{ .stage = stage, .reason = reason, .disposition = .poisoned };
}

fn dependencyFailure(stage: Stage) Failure {
    return poisonedFailure(stage, .dependency_contract);
}

fn validOwnedBytes(buffer: wire.OwnedBytesV1) bool {
    _ = sdk.borrowedBytes(.{ .ptr = buffer.ptr, .len = buffer.len }) catch return false;
    return true;
}

fn emptyOwnedBytes() wire.OwnedBytesV1 {
    return .{ .ptr = null, .len = 0 };
}

fn releaseOwned(api: sdk.Api, buffer: *wire.OwnedBytesV1) void {
    if (buffer.ptr != null or buffer.len != 0) api.bufferRelease()(buffer);
}

fn allZero(values: []const u64) bool {
    for (values) |value| if (value != 0) return false;
    return true;
}

test "checkpoint limits stay below the official ABI ceilings" {
    try validateLimits(.{
        .hard_bytes = 64 * 1024 * 1024,
        .max_section_bytes = 16 * 1024 * 1024,
        .max_string_bytes = 1024 * 1024,
        .max_messages = 4096,
        .max_blocks_per_message = 256,
        .chunk_bytes = 256 * 1024,
    });
    try std.testing.expectError(error.InvalidLimits, validateLimits(.{
        .hard_bytes = wire.MAX_CHECKPOINT_BYTES_V1 + 1,
        .max_section_bytes = 1,
        .max_string_bytes = 1,
        .max_messages = 1,
        .max_blocks_per_message = 1,
        .chunk_bytes = 1,
    }));
    try std.testing.expectError(error.InvalidLimits, validateLimits(.{
        .hard_bytes = 1024,
        .max_section_bytes = 1024,
        .max_string_bytes = 1024,
        .max_messages = 1,
        .max_blocks_per_message = 1,
        .chunk_bytes = 2048,
    }));
}

test "a saved Session that names no Run stands for the last one before it was opened" {
    const Case = struct { told: OperationIds, opened_at: ?OperationIds, left_out: u64 = 0, named: bool };
    for ([_]Case{
        .{ .told = .{ .last_run_id = 5, .last_compact_id = 2 }, .opened_at = null, .named = true },
        .{ .told = .{ .last_run_id = 0, .last_compact_id = 2 }, .opened_at = null, .named = false },
        .{ .told = .{ .last_run_id = 5, .last_compact_id = 0 }, .opened_at = null, .named = false },
        .{ .told = .{ .last_run_id = 0, .last_compact_id = 0 }, .opened_at = .{ .last_run_id = 5, .last_compact_id = 2 }, .named = true },
        .{ .told = .{ .last_run_id = 5, .last_compact_id = 0 }, .opened_at = .{ .last_run_id = 4, .last_compact_id = 2 }, .named = true },
        // A Run or a compaction since then has to be named.
        .{ .told = .{ .last_run_id = 0, .last_compact_id = 0 }, .opened_at = .{ .last_run_id = 4, .last_compact_id = 2 }, .named = false },
        .{ .told = .{ .last_run_id = 5, .last_compact_id = 0 }, .opened_at = .{ .last_run_id = 5, .last_compact_id = 1 }, .named = false },
        .{ .told = .{ .last_run_id = 4, .last_compact_id = 2 }, .opened_at = .{ .last_run_id = 5, .last_compact_id = 2 }, .named = false },
        // Nothing was taken in of Run 6, and AgentCore counts it all the same.
        .{ .told = .{ .last_run_id = 6, .last_compact_id = 2 }, .opened_at = null, .left_out = 6, .named = true },
        .{ .told = .{ .last_run_id = 5, .last_compact_id = 2 }, .opened_at = null, .left_out = 6, .named = false },
        .{ .told = .{ .last_run_id = 6, .last_compact_id = 2 }, .opened_at = null, .named = false },
        .{ .told = .{ .last_run_id = 6, .last_compact_id = 0 }, .opened_at = .{ .last_run_id = 5, .last_compact_id = 2 }, .left_out = 6, .named = true },
        .{ .told = .{ .last_run_id = 0, .last_compact_id = 0 }, .opened_at = .{ .last_run_id = 5, .last_compact_id = 2 }, .left_out = 6, .named = false },
        // Run 5 came after it, and is the last again.
        .{ .told = .{ .last_run_id = 5, .last_compact_id = 2 }, .opened_at = null, .left_out = 4, .named = true },
    }) |case| {
        const expectation: Expectation = .{ .checkpoint_generation = 1, .last_run_id = 5, .last_compact_id = 2, .model = "m", .opened_at = case.opened_at, .left_out_run_id = case.left_out };
        try std.testing.expectEqual(case.named, expectation.names(case.told.last_run_id, case.told.last_compact_id));
    }
}

test "the name of a version says how long the saved Conversation is" {
    for ([_]struct { []const u8, ?u64 }{
        .{ "0:ab:cd", 0 },
        .{ "12876503:ab:cd", 12_876_503 },
        .{ "18446744073709551615:ab:cd", std.math.maxInt(u64) },
        .{ "18446744073709551616:ab:cd", null },
        .{ "none", null },
        .{ ":ab:cd", null },
        .{ "12", null },
        .{ "+12:ab:cd", null },
        .{ "1_2:ab:cd", null },
        .{ "12 :ab:cd", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try std.testing.expectEqual(case[1], ContentId.from(case[0]).?.savedBytes());
    }
}
