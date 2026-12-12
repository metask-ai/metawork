//! A Run's terminal facts, and the one set of rules that says which are legal
//! (S2 of docs/plans/product-owner-architecture.md). Task's acceptance of a
//! terminal brings what is out of bounds within them, because a terminal
//! commits no-fail and write-once (docs/product-architecture.md §4.2): it
//! never refuses. History validation refuses what breaks them, through these
//! same functions. The Renderer decoder holds the same bounds; Control's
//! contract fixture carries terminals at them, which the Renderer test
//! decodes.
//!
//! The rules are the ones history has applied: whatever history accepted
//! stays acceptable, so no stored Run is refused when it loads.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const state = @import("product_task_state");

/// The bound of an environment fault's tool and of its code: the Agent's.
pub const fault_text_bytes = agent.EnvironmentFault.text_bytes;

/// Whether a phase and an outcome may end a Run together.
pub fn phaseOutcomeLegal(phase: state.RunPhase, outcome: state.RunOutcome) bool {
    return switch (phase) {
        .failed => outcome == .failed or outcome == .dependency_contract_failure,
        .completed => outcome == .completed,
        .stopped => outcome == .stopped,
        .cancelled => outcome == .cancelled,
        .interrupted => outcome == .interrupted,
        .queued, .running, .waiting_ui, .stopping => false,
    };
}

/// Whether a Run that ended for this cause may keep an environment fault:
/// only the environment breaker's cause names one.
pub fn faultBelongsTo(cause: ?state.RunCause) bool {
    return cause == .environment_unavailable;
}

/// Whether an environment fault's texts may be kept: a tool of 1 to
/// `fault_text_bytes` bytes and a code of at most as many, both UTF-8.
pub fn faultTextsLegal(tool: []const u8, code: []const u8) bool {
    return tool.len != 0 and tool.len <= fault_text_bytes and code.len <= fault_text_bytes and
        std.unicode.utf8ValidateSlice(tool) and std.unicode.utf8ValidateSlice(code);
}

/// An observed fault whose texts may be kept, else none: a fault that names
/// no tool is as if none was observed, as the Agent treats one.
pub fn observedFault(fault: ?agent.EnvironmentFault) ?agent.EnvironmentFault {
    const value = fault orelse return null;
    return if (faultTextsLegal(value.toolName(), value.codeName())) value else null;
}

/// The fault a Run keeps: a legal one that belongs to its cause, else none.
pub fn keptFault(cause: ?state.RunCause, fault: ?agent.EnvironmentFault) ?agent.EnvironmentFault {
    return if (faultBelongsTo(cause)) observedFault(fault) else null;
}

/// The fault a Run's view shows, which its guidance follows: none when the
/// tool or the code holds a credential, so a hidden fault points nowhere.
pub fn shownFault(fault: ?*const agent.EnvironmentFault, holds_credential: bool) ?*const agent.EnvironmentFault {
    return if (holds_credential) null else fault;
}

/// Whether a diagnostic may be kept: within its bound and wholly UTF-8.
pub fn diagnosticLegal(text: []const u8, max_bytes: usize) bool {
    return text.len <= max_bytes and std.unicode.utf8ValidateSlice(text);
}

/// The length of the longest legal prefix of `text`: within `max_bytes`, and
/// ending before the first byte that is not part of a whole UTF-8 character.
pub fn legalTextLength(text: []const u8, max_bytes: usize) usize {
    const limit = @min(text.len, max_bytes);
    var end: usize = 0;
    while (end < limit) {
        const length = std.unicode.utf8ByteSequenceLength(text[end]) catch break;
        if (length > limit - end or !std.unicode.utf8ValidateSlice(text[end..][0..length])) break;
        end += length;
    }
    return end;
}

/// Whether a model error observation may be kept: what the Agent accepts
/// from AgentCore.
pub fn modelErrorLegal(detail: *const agent.ModelError) bool {
    _ = agent.ModelError.init(detail.view()) catch return false;
    return true;
}

/// A projected model error brought within its bounds: each text cut back to
/// its longest legal prefix. None when the message is empty then, because an
/// observation without a message says nothing to show.
pub fn keptModelError(value: state.RunModelError) ?state.RunModelError {
    var result = value;
    const detail = &result.detail;
    detail.message.len = legalTextLength(detail.message.bytes[0..detail.message.len], detail.message.bytes.len);
    inline for (.{ "code", "type", "request_id" }) |field| {
        if (@field(detail, field)) |*text| text.len = legalTextLength(text.bytes[0..text.len], text.bytes.len);
    }
    if (!modelErrorLegal(detail)) return null;
    return result;
}

test "a phase and an outcome end a Run together only as a pair" {
    try std.testing.expect(phaseOutcomeLegal(.failed, .failed));
    try std.testing.expect(phaseOutcomeLegal(.failed, .dependency_contract_failure));
    try std.testing.expect(phaseOutcomeLegal(.stopped, .stopped));
    try std.testing.expect(!phaseOutcomeLegal(.completed, .failed));
    try std.testing.expect(!phaseOutcomeLegal(.running, .completed));
}

test "an environment fault is kept only with its cause and a tool, within bounds" {
    const bash: agent.EnvironmentFault = .init("Bash", "working_dir_unavailable", 3, 3);
    try std.testing.expect(keptFault(.environment_unavailable, bash) != null);
    try std.testing.expect(keptFault(.tool_failure, bash) == null);
    try std.testing.expect(keptFault(.environment_unavailable, .init("", "working_dir_unavailable", 3, 3)) == null);
    try std.testing.expect(keptFault(.environment_unavailable, .init("Bash", "", 3, 3)) != null);
    try std.testing.expect(faultTextsLegal("x" ** fault_text_bytes, "x" ** fault_text_bytes));
    try std.testing.expect(!faultTextsLegal("x" ** (fault_text_bytes + 1), "x"));
    try std.testing.expect(!faultTextsLegal("Ba\xffsh", "x"));
    try std.testing.expect(shownFault(&bash, true) == null);
    try std.testing.expect(shownFault(&bash, false) != null);
}

test "a diagnostic keeps its longest legal prefix" {
    try std.testing.expectEqual(@as(usize, 5), legalTextLength("plain", 512));
    try std.testing.expectEqual(@as(usize, 3), legalTextLength("abc\xc3", 512));
    try std.testing.expectEqual(@as(usize, 3), legalTextLength("abc\xffdef", 512));
    try std.testing.expectEqual(@as(usize, 3), legalTextLength("abc\xc3\xa9", 4));
    try std.testing.expectEqual(@as(usize, 5), legalTextLength("abc\xc3\xa9", 5));
    try std.testing.expect(diagnosticLegal("abc\xc3\xa9", 5));
    try std.testing.expect(!diagnosticLegal("abc\xc3", 512));
    try std.testing.expect(!diagnosticLegal("abcdef", 5));
}

test "a model error keeps whole characters and needs a message" {
    var value: state.RunModelError = .{ .detail = try agent.ModelError.init(.{
        .run_id = 7,
        .category = .authentication,
        .message = "refused \xc3\xa9",
        .code = "code",
        .type = null,
        .request_id = null,
        .http_status = null,
        .retry = .unknown,
        .attempts = 1,
        .truncated = false,
    }) };
    try std.testing.expect(keptModelError(value) != null);
    // A projection that cut the last character in two.
    value.detail.message.len -= 1;
    const kept = keptModelError(value).?;
    try std.testing.expectEqualStrings("refused ", kept.detail.view().message);
    value.detail.message.len = 0;
    try std.testing.expect(keptModelError(value) == null);
}
