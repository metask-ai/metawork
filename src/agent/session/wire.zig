//! AgentCore wire decoding and bounded protocol mappings.
//!
//! This module is intentionally independent from Session and Runtime.  It
//! validates borrowed SDK payloads and produces typed values; lifecycle and
//! callback ownership stay in session.zig.

const std = @import("std");
const sdk = @import("metask_agentcore");
const wire = sdk.types;
const control = @import("control.zig");
const Protocol = @import("agent_protocol").Protocol;

pub fn decodeUiRequest(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) sdk.DecodeError!sdk.ParsedUiRequest {
    if (!std.unicode.utf8ValidateSlice(encoded)) return error.MalformedJson;
    var parsed = try sdk.decodeUiRequest(allocator, encoded);
    errdefer parsed.deinit();
    if (!uiRequestTextValid(parsed.value)) return error.InvalidPayload;
    return parsed;
}

pub const ParsedPermissionRequest = struct {
    parsed: sdk.ParsedUiRequest,

    pub fn value(self: *const ParsedPermissionRequest) sdk.PermissionRequest {
        return switch (self.parsed.value) {
            .permission => |permission| permission,
            .ask_question => unreachable,
        };
    }

    pub fn deinit(self: *ParsedPermissionRequest) void {
        self.parsed.deinit();
        self.* = undefined;
    }
};

pub fn decodePermissionRequest(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) (sdk.DecodeError || error{UnsupportedUiRequest})!ParsedPermissionRequest {
    var parsed = try decodeUiRequest(allocator, encoded);
    errdefer parsed.deinit();
    switch (parsed.value) {
        .permission => return .{ .parsed = parsed },
        .ask_question => return error.UnsupportedUiRequest,
    }
}

pub fn decodeCoreEvent(
    allocator: std.mem.Allocator,
    encoded: []const u8,
) sdk.DecodeError!sdk.ParsedCoreEvent {
    if (!std.unicode.utf8ValidateSlice(encoded)) return error.MalformedJson;
    var parsed = try sdk.decodeCoreEvent(allocator, encoded);
    errdefer parsed.deinit();
    if (parsed.value == .known) try repairToolText(parsed.arena.allocator(), &parsed.value.known);
    if (!coreEventTextValid(parsed.value)) return error.InvalidPayload;
    return parsed;
}

/// What a tool put out may hold any bytes, such as a line Grep found in a GBK
/// file: Core sends the event before it repairs its own copy. One such file
/// must not end the Run. Ids, names, states and paths are not replaced: one
/// that is not UTF-8 is still refused.
fn repairToolText(arena: std.mem.Allocator, event: *sdk.CoreEvent) std.mem.Allocator.Error!void {
    const text = switch (event.*) {
        .tool_result => |*result| &result.content,
        .tool_progress => |*progress| &progress.text,
        .environment_fault => |*fault| &fault.detail,
        else => return,
    };
    if (std.unicode.utf8ValidateSlice(text.*)) return;
    const storage = try arena.alloc(u8, text.len * "\u{FFFD}".len);
    text.* = storage[0..copyAsUtf8(storage, text.*).len];
}

/// Keeps as much of `bytes` as fits and reads as UTF-8: the end never splits a
/// character and each byte that is not UTF-8 becomes U+FFFD, as in the copy
/// Core gives the model. Only for text to be read, never for what names or
/// decides something.
pub fn copyAsUtf8(storage: []u8, bytes: []const u8) struct { len: usize, truncated: bool } {
    var read: usize = 0;
    var written: usize = 0;
    while (read < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[read]) catch 1;
        const valid = len <= bytes.len - read and std.unicode.utf8ValidateSlice(bytes[read..][0..len]);
        const text: []const u8 = if (valid) bytes[read..][0..len] else "\u{FFFD}";
        if (text.len > storage.len - written) return .{ .len = written, .truncated = true };
        @memcpy(storage[written..][0..text.len], text);
        written += text.len;
        read += if (valid) len else 1;
    }
    return .{ .len = written, .truncated = false };
}

/// Session callbacks open AgentCore's extended observations for
/// `environment_fault`. Every other extended kind is accepted and dropped at
/// the callback: a refused observation would end the Run and poison the
/// Session, and some (`config_changed` after a mode change) arrive with no
/// Run. Diagnostic `diag_*` observations stay closed.
pub const callback_flags: u64 = wire.CALLBACK_FLAG_EXTENDED_EVENTS;

/// What the Session does with an extended observation it opened, or with a
/// `notification`. That one is behind no flag: Core sends it, for one, when a
/// compaction inside a Run could not write its summary.
pub const ExtendedObservation = enum {
    /// Recorded on the Run, never queued for Product.
    environment_fault,
    /// Accepted and discarded where it arrives.
    dropped,
};

pub fn extendedObservation(event: sdk.DecodedCoreEvent) ?ExtendedObservation {
    return switch (event) {
        .unknown => null,
        .known => |known| switch (known) {
            .environment_fault => .environment_fault,
            .stream_begin,
            .set_current_tool,
            .clear_current_tool,
            .ui_request_pending,
            .ui_request_resolved,
            .policy_decision,
            .context_projection,
            .config_changed,
            .session_lifecycle,
            .agent_lifecycle,
            .tasks_changed,
            // MetaWork reads a shared session's title from its saved copy.
            .session_title_updated,
            // Words for a person beside what other events already say: Core
            // sends one when it compacts by itself without a summary, which
            // `auto_compact` reports. No flag closes it.
            .notification,
            // Once a Session had a goal, every Run in it reports the goal's
            // usage as it ends. Product counts rounds, not usage.
            .goal_updated,
            // How long a request has waited. `run_state` and `retry_notice`
            // say that it is being retried.
            .wait_notice,
            .retry_attempt,
            => .dropped,
            else => null,
        },
    };
}

pub const DegradableCoreEvent = enum {
    file_changes,
    other,
    invalid,
};

/// Classifies a borrowed callback payload without copying or materializing its
/// value. This is only for deciding whether a supplemental `file_changes`
/// observation may be dropped under local resource pressure. The canonical
/// event envelope is exactly one top-level object field; malformed, ambiguous,
/// or excessively nested input must remain fatal.
pub fn classifyDegradableCoreEvent(encoded: []const u8) DegradableCoreEvent {
    var stack_storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&stack_storage);
    const allocator = fixed.allocator();
    var scanner = std.json.Scanner.initCompleteInput(allocator, encoded);
    defer scanner.deinit();

    const begin = scanner.next() catch return .invalid;
    if (begin != .object_begin) return .invalid;
    const tag_token = scanner.nextAllocMax(allocator, .alloc_if_needed, 64) catch
        return .invalid;
    const tag = switch (tag_token) {
        .string => |value| value,
        .allocated_string => |value| value,
        else => return .invalid,
    };
    const is_file_changes = std.mem.eql(u8, tag, "file_changes");
    scanner.skipValue() catch return .invalid;
    const object_end = scanner.next() catch return .invalid;
    if (object_end != .object_end) return .invalid;
    const document_end = scanner.next() catch return .invalid;
    if (document_end != .end_of_document) return .invalid;
    return if (is_file_changes) .file_changes else .other;
}

fn coreEventTextValid(event: sdk.DecodedCoreEvent) bool {
    return switch (event) {
        .unknown => |unknown| validUtf8(&.{ unknown.tag, unknown.payload_json }),
        .known => |known| switch (known) {
            .diag_turn_begin,
            .diag_turn_end,
            .diag_model_request,
            .diag_compact_request,
            .diag_compact_begin,
            .diag_compact_end,
            .diag_tool_stage,
            .diag_breaker_tripped,
            .diag_cache_break,
            .diag_continuation,
            .diag_run_end,
            // Opened only by the teamwork preview, which RuntimeConfigV1.preview
            // leaves off.
            .teamwork_snapshot,
            .teamwork_event,
            // Names the `request_overrides` a route leaves out, which MetaWork
            // never sets.
            .request_overrides_unsent,
            => false,
            // Opened by `callback_flags`, or behind no flag, and discarded unread.
            .stream_begin,
            .set_current_tool,
            .clear_current_tool,
            .ui_request_pending,
            .ui_request_resolved,
            .policy_decision,
            .context_projection,
            .config_changed,
            .session_lifecycle,
            .agent_lifecycle,
            .tasks_changed,
            .session_title_updated,
            .notification,
            .goal_updated,
            .wait_notice,
            .retry_attempt,
            => true,
            .environment_fault => |fault| validUtf8(&.{ fault.tool, fault.code, fault.detail }),
            .input_adopted => true,
            .text_chunk, .thinking_chunk => |text| std.unicode.utf8ValidateSlice(text),
            .tool_start => |tool| validUtf8(&.{ tool.id, tool.name, tool.input }),
            .tool_progress => |progress| validUtf8(&.{ progress.id, progress.text }),
            .progress => |progress| validUtf8(&.{ progress.tool_name, progress.tool_input }),
            .tool_result => |result| {
                if (!validUtf8(&.{ result.id, result.name, result.input, result.content })) return false;
                if (comptime @hasField(@TypeOf(result), "file_refs")) {
                    if (result.file_refs) |refs| {
                        for (refs) |reference| {
                            if (!std.unicode.utf8ValidateSlice(reference.title) or
                                !std.unicode.utf8ValidateSlice(reference.kind)) return false;
                            if (!fileLocatorTextValid(reference.locator)) return false;
                        }
                    }
                }
                return true;
            },
            .file_changes => |value| {
                if (!validUtf8(&.{ value.id, value.name })) return false;
                for (value.changes) |change| {
                    if (!fileLocatorTextValid(change.locator) or
                        (change.from_locator != null and
                            !fileLocatorTextValid(change.from_locator.?)) or
                        !validUtf8(&.{
                            change.tool,
                            change.tool_use_id,
                            change.unified_diff orelse "",
                        })) return false;
                }
                return true;
            },
            .output_segment_begin,
            .output_segment_end,
            .thinking_discarded,
            .usage,
            .retry_notice,
            .stream_done,
            => true,
            .prompt_manifest => |manifest| {
                for (manifest.sections) |section|
                    if (!std.unicode.utf8ValidateSlice(section.id)) return false;
                return true;
            },
            .run_state => |state| {
                if (state.run_id == 0) return false;
                for (state.in_flight_tools) |tool|
                    if (!validUtf8(&.{ tool.tool_call_id, tool.name })) return false;
                return true;
            },
            .model_error => |value| validUtf8(&.{
                value.message,
                value.code orelse "",
                value.type orelse "",
                value.request_id orelse "",
            }),
            .context_warning => |warning| std.unicode.utf8ValidateSlice(warning.level),
            .auto_compact => |compact| std.unicode.utf8ValidateSlice(compact.cause),
            .permission_provenance => |value| validUtf8(&.{
                value.matched_rule_id orelse "",
                value.session_id,
                value.tool_call_id,
                value.request_id orelse "",
                value.tool.name,
                value.tool.binding,
                value.canonical_arguments_digest,
            }),
        },
    };
}

fn fileLocatorTextValid(locator: sdk.FileReferenceLocator) bool {
    return switch (locator) {
        .workspace_path, .absolute_path => |path| std.unicode.utf8ValidateSlice(path),
        .uri => |uri| std.unicode.utf8ValidateSlice(uri),
    };
}

fn uiRequestTextValid(request: sdk.UiRequest) bool {
    return switch (request) {
        .ask_question => |questions| questions: {
            for (questions) |question| {
                if (!validUtf8(&.{ question.question, question.header })) break :questions false;
                for (question.options) |option|
                    if (!validUtf8(&.{ option.label, option.description, option.preview }))
                        break :questions false;
            }
            break :questions true;
        },
        .permission => |permission| validUtf8(&.{
            permission.type,
            permission.request_id,
            permission.session_id,
            permission.tool_call_id,
            permission.tool.name,
            permission.tool.binding,
            permission.tool.server orelse "",
            permission.canonical_arguments_digest,
            permission.arguments_json,
            if (permission.candidate) |candidate| candidate.rule_id else "",
            if (permission.candidate) |candidate| candidate.target orelse "" else "",
            permission.reason orelse "",
        }),
    };
}

fn validUtf8(values: []const []const u8) bool {
    for (values) |value|
        if (!std.unicode.utf8ValidateSlice(value)) return false;
    return true;
}

/// Selects a Core execution adapter, not the identity of the configured service.
pub fn providerKindCode(value: Protocol) u32 {
    return switch (value) {
        .anthropic_messages => wire.PROVIDER_ANTHROPIC,
        .openai_responses, .openai_chat_completions => wire.PROVIDER_OPENAI,
        .gemini_native => wire.PROVIDER_GEMINI,
    };
}

pub fn protocolKindCode(value: Protocol) u32 {
    return switch (value) {
        .openai_responses => wire.OPENAI_PROTOCOL_RESPONSES,
        // ABI revision 24 uses code zero for these three explicit protocols.
        // That wire encoding does not define a MetaWork protocol default.
        .openai_chat_completions, .anthropic_messages, .gemini_native => wire.PROTOCOL_DEFAULT,
    };
}

test "Session protocol selection maps to the canonical AgentCore ABI" {
    try std.testing.expectEqual(wire.OPENAI_PROTOCOL_RESPONSES, protocolKindCode(.openai_responses));
    try std.testing.expectEqual(wire.PROTOCOL_DEFAULT, protocolKindCode(.openai_chat_completions));
    try std.testing.expectEqual(wire.PROTOCOL_DEFAULT, protocolKindCode(.anthropic_messages));
    try std.testing.expectEqual(wire.PROTOCOL_DEFAULT, protocolKindCode(.gemini_native));
}

pub fn permissionModeCode(value: control.PermissionMode) u32 {
    return switch (value) {
        .default => wire.PERMISSION_DEFAULT,
        .accept_edits => wire.PERMISSION_ACCEPT_EDITS,
        .auto => wire.PERMISSION_AUTO,
        .dont_ask => wire.PERMISSION_DONT_ASK,
        .full_access => wire.PERMISSION_FULL_ACCESS,
    };
}

pub fn shellPolicyCode(value: control.ShellPolicy) u32 {
    return switch (value) {
        .disabled => wire.SHELL_DISABLED,
        .sandboxed => wire.SHELL_SANDBOXED,
        .unrestricted => wire.SHELL_UNRESTRICTED,
    };
}

pub fn skillPolicy(
    granted_skill_ids: []const []const u8,
    views: []wire.BytesViewV1,
) error{InvalidSkillPolicy}!wire.SkillPolicyV1 {
    if (views.len != granted_skill_ids.len) return error.InvalidSkillPolicy;
    for (granted_skill_ids, 0..) |skill_id, index| {
        if (skill_id.len == 0 or !std.unicode.utf8ValidateSlice(skill_id))
            return error.InvalidSkillPolicy;
        for (granted_skill_ids[0..index]) |prior|
            if (std.mem.eql(u8, prior, skill_id)) return error.InvalidSkillPolicy;
        views[index] = sdk.bytesView(skill_id);
    }
    return .{
        .struct_size = @sizeOf(wire.SkillPolicyV1),
        .reserved0 = 0,
        .granted_skill_ids = if (views.len == 0) null else views.ptr,
        .granted_skill_id_count = views.len,
        .granted_skill_states = null,
        .reserved = @splat(0),
    };
}

test "AgentCore JSON callbacks reject invalid UTF-8 at the ownership boundary" {
    const invalid_event =
        "{\"tool_result\":{\"id\":[203],\"name\":\"Bash\",\"input\":\"{}\",\"content\":\"\",\"is_error\":false,\"elapsed_ms\":1}}";
    try std.testing.expectError(
        error.InvalidPayload,
        decodeCoreEvent(std.testing.allocator, invalid_event),
    );
    try std.testing.expectError(
        error.InvalidPayload,
        decodeCoreEvent(std.testing.allocator, "{\"model_error\":{\"run_id\":1,\"category\":\"unknown\",\"message\":[203],\"retry\":\"unknown\",\"attempts\":1}}"),
    );

    const invalid_ui =
        "{\"ask_question\":[{\"question\":[203],\"header\":\"Choice\",\"multi\":false,\"options\":[]}]}";
    try std.testing.expectError(
        error.InvalidPayload,
        decodeUiRequest(std.testing.allocator, invalid_ui),
    );
}

test "bytes that are not UTF-8 are replaced in what a tool put out and refused in what names it" {
    const allocator = std.testing.allocator;
    // "a", GBK for two characters, a character cut short, "b".
    const bytes = "[97,214,208,206,196,228,184,98]";
    const kept = "a" ++ "\u{FFFD}" ** 6 ++ "b";
    var result = try decodeCoreEvent(allocator, "{\"tool_result\":{\"id\":\"tool-1\",\"name\":\"Grep\",\"input\":\"{}\",\"content\":" ++ bytes ++ ",\"is_error\":false}}");
    defer result.deinit();
    try std.testing.expectEqualStrings(kept, result.value.known.tool_result.content);
    var progress = try decodeCoreEvent(allocator, "{\"tool_progress\":{\"id\":\"tool-1\",\"text\":" ++ bytes ++ "}}");
    defer progress.deinit();
    try std.testing.expectEqualStrings(kept, progress.value.known.tool_progress.text);
    var fault = try decodeCoreEvent(allocator, "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"gone\",\"detail\":" ++ bytes ++ ",\"count\":1,\"limit\":3}}");
    defer fault.deinit();
    try std.testing.expectEqualStrings(kept, fault.value.known.environment_fault.detail);

    for ([_][]const u8{
        "{\"tool_result\":{\"id\":[203],\"name\":\"Grep\",\"input\":\"{}\",\"content\":[203],\"is_error\":false}}",
        "{\"tool_result\":{\"id\":\"tool-1\",\"name\":[203],\"input\":\"{}\",\"content\":[203],\"is_error\":false}}",
        "{\"tool_result\":{\"id\":\"tool-1\",\"name\":\"Read\",\"input\":\"{}\",\"content\":[203],\"is_error\":false,\"file_refs\":[{\"locator\":{\"workspace_path\":[203]},\"title\":\"a\",\"kind\":\"file\"}]}}",
        "{\"tool_progress\":{\"id\":[203],\"text\":[203]}}",
    }) |encoded| try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(allocator, encoded));
}

test "a permission request carries the MCP server and the reason AgentCore names" {
    const allocator = std.testing.allocator;
    const Request = struct {
        fn alloc(tool: []const u8, tail: []const u8) ![]u8 {
            return std.fmt.allocPrint(
                allocator,
                "{{\"type\":\"permission\",\"request_id\":\"{s}\",\"session_id\":\"{s}\",\"run_id\":9,\"tool_call_id\":\"tool-9\",\"tool\":{{{s}}},\"canonical_arguments_digest\":\"{s}\",\"policy_generation\":1,\"arguments_json\":\"{{}}\",\"hard_to_undo\":true,\"responses\":[\"deny_once\",\"allow_once\"],\"candidate\":null{s}}}",
                .{ "1" ** 64, "0" ** 23 ++ "1", tool, "2" ** 64, tail },
            );
        }
    };
    const mcp_tool = "\"namespace\":\"mcp\",\"name\":\"echo\",\"binding\":\"" ++ "3" ** 64 ++ "\",\"server\":";
    const bash_tool = "\"namespace\":\"builtin\",\"name\":\"Bash\",\"binding\":\"" ++ "0" ** 64 ++ "\"";
    const mcp_json = try Request.alloc(mcp_tool ++ "\"docs\"", "");
    defer allocator.free(mcp_json);
    var mcp = try decodePermissionRequest(allocator, mcp_json);
    defer mcp.deinit();
    try std.testing.expectEqualStrings("docs", mcp.value().tool.server.?);
    try std.testing.expectEqual(@as(?[]const u8, null), mcp.value().reason);

    const bash_json = try Request.alloc(bash_tool, ",\"reason\":\"credential_to_file\"");
    defer allocator.free(bash_json);
    var bash = try decodePermissionRequest(allocator, bash_json);
    defer bash.deinit();
    try std.testing.expectEqualStrings("credential_to_file", bash.value().reason.?);
    try std.testing.expectEqual(@as(?[]const u8, null), bash.value().tool.server);

    for ([_][2][]const u8{
        .{ mcp_tool ++ "[203]", "" },
        .{ bash_tool, ",\"reason\":[203]" },
    }) |parts| {
        const invalid = try Request.alloc(parts[0], parts[1]);
        defer allocator.free(invalid);
        try std.testing.expectError(error.InvalidPayload, decodePermissionRequest(allocator, invalid));
    }
}

test "AgentCore unopened teamwork and diagnostic callback events are refused" {
    for ([_][]const u8{
        "{\"diag_breaker_tripped\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"same_err_count\":3}}",
        "{\"teamwork_snapshot\":{\"run_id\":\"run-7\",\"goal\":\"Add feature.txt\",\"phase\":\"implementing\",\"done\":0,\"total\":0,\"seats\":[],\"budget\":{\"cap_usd\":5,\"spent_usd\":0},\"audit\":{\"used\":0,\"max\":2,\"last\":null},\"candidates\":[]}}",
        "{\"teamwork_event\":{\"change\":{\"kind\":\"phase\",\"from\":\"approved\",\"to\":\"implementing\"},\"snapshot\":{\"run_id\":\"run-7\",\"goal\":\"Add feature.txt\",\"phase\":\"implementing\",\"done\":0,\"total\":0,\"seats\":[],\"budget\":{\"cap_usd\":5,\"spent_usd\":0},\"audit\":{\"used\":0,\"max\":2,\"last\":null},\"candidates\":[]}}}",
        "{\"request_overrides_unsent\":{\"fields\":[\"temperature\"],\"protocol\":\"anthropic_messages\",\"message\":\"left out\"}}",
    }) |encoded| try std.testing.expectError(error.InvalidPayload, decodeCoreEvent(std.testing.allocator, encoded));
}

test "opened extended observations decode and say how the Session treats them" {
    try std.testing.expectEqual(wire.CALLBACK_FLAG_EXTENDED_EVENTS, callback_flags);
    for ([_][]const u8{
        "{\"stream_begin\":null}",
        "{\"set_current_tool\":{\"name\":\"Read\"}}",
        "{\"clear_current_tool\":null}",
        "{\"config_changed\":{\"mode\":\"default\"}}",
        "{\"session_lifecycle\":{\"created\":\"0123456789abcdef01234567\"}}",
        "{\"agent_lifecycle\":{\"spawned\":{\"id\":\"job_1\",\"agent_type\":\"Explore\",\"desc\":\"look around\",\"foreground\":true}}}",
        "{\"tasks_changed\":{\"invalidated\":{}}}",
        "{\"context_projection\":{\"kind\":\"large_tool_result_truncation\",\"changed_items\":1,\"bytes_before\":10,\"bytes_after\":5,\"active_messages\":3,\"cause\":\"pressure\"}}",
        "{\"ui_request_pending\":{\"tool_use_id\":\"tu_3\",\"request_json\":\"{}\"}}",
        "{\"ui_request_resolved\":null}",
        "{\"policy_decision\":{\"trace_id\":\"0123456789ab\",\"depth\":0,\"id\":\"tool-1\",\"tool\":\"Bash\",\"decision\":\"allow\",\"source\":\"permission_chain\",\"allowed\":true}}",
        "{\"notification\":{\"message\":\"Older messages were dropped from the model's context without a summary.\"}}",
        "{\"session_title_updated\":{\"session_id\":\"0123456789abcdef01234567\",\"title\":\"Fix it\",\"display_label\":\"Fix it\",\"title_source\":\"auto\"}}",
        "{\"goal_updated\":{\"id\":\"0123456789abcdef01234567\",\"objective\":\"ship it\",\"status\":\"active\",\"token_budget\":null,\"tokens_used\":0,\"time_used_ms\":0,\"created_at_ms\":1,\"updated_at_ms\":1}}",
        "{\"wait_notice\":{\"seq\":1,\"active\":true,\"kind\":\"unreachable\",\"elapsed_ms\":2500,\"remaining_delay_ms\":1000,\"attempt\":2,\"max\":64,\"reason\":\"connection_failed\",\"leave_recovery_note\":false,\"outage_elapsed_ms\":2500}}",
        "{\"retry_attempt\":{\"attempt\":2,\"max\":3,\"outage_elapsed_ms\":1150,\"reason\":\"stream_interrupted\"}}",
    }) |encoded| {
        var parsed = try decodeCoreEvent(std.testing.allocator, encoded);
        defer parsed.deinit();
        try std.testing.expectEqual(ExtendedObservation.dropped, extendedObservation(parsed.value).?);
    }
    var fault = try decodeCoreEvent(std.testing.allocator, "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"working_dir_unavailable\",\"detail\":\"gone\",\"count\":1,\"limit\":3}}");
    defer fault.deinit();
    try std.testing.expectEqual(ExtendedObservation.environment_fault, extendedObservation(fault.value).?);
    var text = try decodeCoreEvent(std.testing.allocator, "{\"text_chunk\":\"hello\"}");
    defer text.deinit();
    try std.testing.expectEqual(@as(?ExtendedObservation, null), extendedObservation(text.value));
    try std.testing.expectError(
        error.InvalidPayload,
        decodeCoreEvent(std.testing.allocator, "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":[203],\"detail\":\"gone\",\"count\":1,\"limit\":3}}"),
    );
}

test "degradable event classifier accepts only one valid file_changes envelope" {
    try std.testing.expectEqual(
        DegradableCoreEvent.file_changes,
        classifyDegradableCoreEvent(
            "{\"file_changes\":{\"changes\":[],\"overflow\":true,\"lost\":false}}",
        ),
    );
    try std.testing.expectEqual(
        DegradableCoreEvent.file_changes,
        classifyDegradableCoreEvent(
            "{\"file_\\u0063hanges\":{\"changes\":[]}}",
        ),
    );
    try std.testing.expectEqual(
        DegradableCoreEvent.other,
        classifyDegradableCoreEvent("{\"text_chunk\":\"hello\"}"),
    );
    try std.testing.expectEqual(
        DegradableCoreEvent.invalid,
        classifyDegradableCoreEvent("{}"),
    );
    try std.testing.expectEqual(
        DegradableCoreEvent.invalid,
        classifyDegradableCoreEvent("{\"file_changes\":{},\"usage\":{}}"),
    );
    try std.testing.expectEqual(
        DegradableCoreEvent.invalid,
        classifyDegradableCoreEvent("{\"file_changes\":{}"),
    );
}
