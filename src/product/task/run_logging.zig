//! Product's finalized Run observation. Only typed facts cross the Sink port.
const std = @import("std");
const log = @import("metawork_log_contract");
const state = @import("product_task_state");
const agent = @import("metawork_agent_contract");

pub const Finalization = enum { live, history_load };
const Interruption = enum { none, execution_lost, task_close, app_shutdown, previous_exit };

fn interruption(run: *const state.RunRecord, cause: ?state.RunCause) Interruption {
    return switch (cause orelse return .none) {
        .app_shutdown => .app_shutdown,
        .session_close => if (run.terminal_payload.event_delivery_lost and
            run.terminal_payload.session_disposition_at_completion == .poisoned) .execution_lost else .task_close,
        else => .none,
    };
}

fn providerOrigin(category: agent.ModelError.Category) log.Origin {
    return switch (category) {
        .authentication, .permission, .payment_required, .rate_limited, .overloaded, .server_error, .stream_interrupted => .external_service,
        .timeout, .connection, .unexpected_html => .environment,
        .context_window, .output_limit => .user,
        .invalid_request, .not_found => .internal,
        .unknown => .unknown,
    };
}

/// Why Core compacted during a Run, in its own names. Its set is open: a name
/// not listed here is recorded as `other`, never as the text it came in.
const AutoCompactCause = enum {
    pre_sampling_pending_turn_threshold,
    pre_sampling_previous_model_smaller_window,
    post_tool_follow_up_threshold,
    context_window_exceeded_recovery,
    context_window_exceeded_trim,
    durable_capacity_threshold,
    durable_capacity_recovery,
    summary_fallback,
    tool_result_pressure,
    other,
};

/// One compaction Core made by itself; a manual one is `task.compact_finished`.
pub fn contextCompacted(sink: log.Sink, task_id: u64, run_id: u64, compact: anytype, duration_ms: ?u64) void {
    const cause = std.meta.stringToEnum(AutoCompactCause, compact.cause) orelse .other;
    // Both dropped the earlier messages and left no summary of them.
    const unsummarized = cause == .summary_fallback or cause == .context_window_exceeded_trim;
    sink.record(if (unsummarized) .warn else .info, .@"run.context_compacted", .{
        .task_id = task_id,
        .run_id = run_id,
        .cause = cause,
        .origin = if (unsummarized) @as(?log.Origin, .unknown) else null,
        .before_tokens = compact.before_tokens,
        .after_tokens = compact.after_tokens,
        .dropped = compact.dropped,
        .kept = compact.kept,
        .duration_ms = duration_ms,
    });
}

/// What a Run is doing, or was doing until now.
pub fn phase(sink: log.Sink, comptime event: log.Event, task_id: u64, run_id: u64, stay: state.run_phases.Stay) void {
    sink.record(.info, event, .{ .task_id = task_id, .run_id = run_id, .phase = stay.phase, .phase_ms = stay.elapsed_ms, .tool = stay.tool });
}

fn phaseTimes(meter: *const state.run_phases.Meter, run_id: u64) ?log.RunPhaseTimes {
    if (meter.run_id != run_id) return null;
    const spent = &meter.spent_ms;
    return .{
        .model_ms = spent.get(.model),
        .tools_ms = spent.get(.tools),
        .review_ms = spent.get(.review),
        .user_ms = spent.get(.user),
        .retry_ms = spent.get(.retry),
        .compact_ms = spent.get(.compact),
        .other_ms = spent.get(.other),
    };
}

pub const Classification = struct { level: log.Level, origin: ?log.Origin, interruption: Interruption };

pub fn classify(run: *const state.RunRecord, facts: state.ProductTerminalFacts, source: Finalization) Classification {
    const reason: Interruption = if (source == .history_load) .previous_exit else interruption(run, facts.cause);
    const model = run.terminal_payload.model_error;
    if (facts.outcome == .completed) return .{ .interruption = reason, .level = .info, .origin = null };
    if (facts.outcome == .stopped and facts.cause == .permission_required) return .{ .interruption = reason, .level = .info, .origin = null };
    const cause = facts.cause orelse return .{ .interruption = reason, .level = .@"error", .origin = .unknown };
    const origin: log.Origin = switch (cause) {
        .session_close => if (reason == .execution_lost) .unknown else .user,
        .app_shutdown, .user_cancel, .approval_mode_change, .account_logout, .edit_and_rerun => .user,
        .image_input_unsupported, .stale_catalog, .skill_not_found, .invalid_skill_arguments, .skill_unavailable, .skill_policy_violation, .permission_required => .user,
        .provider_failure => if (model) |value| providerOrigin(value.detail.category) else .unknown,
        .agent_failure, .dependency_contract_failure, .event_pipeline_failure, .event_payload_too_large, .queue_capacity_failure, .ui_pipeline_failure => .internal,
        // The terminal cannot identify why a tool failed or a deadline expired.
        .tool_failure, .timeout => .unknown,
        // A missing working folder, a command that cannot start, a connector.
        .environment_unavailable => .environment,
        // Core configuration budgets (including checkpoints and catalogs).
        .resource_limit => .internal,
        .conversation_too_large, .checkpoint_item_too_large, .admission_budget_unknown, .max_turns => .unknown,
    };
    const normal = switch (facts.outcome) {
        .interrupted => reason == .task_close or reason == .app_shutdown,
        .stopped, .cancelled => switch (cause) {
            .user_cancel, .approval_mode_change, .account_logout, .edit_and_rerun => true,
            else => false,
        },
        else => false,
    };
    return .{ .interruption = reason, .level = if (normal) .info else .@"error", .origin = origin };
}

pub fn finished(sink: log.Sink, task: *const state.Task, run: *const state.RunRecord, source: Finalization, process_for_session: ?*const fn (u64) ?u32) void {
    const facts = state.productTerminalFacts(run).?;
    const model = run.terminal_payload.model_error;
    const classification = classify(run, facts, source);
    const reason = classification.interruption;
    var tool_calls: usize = 0;
    var tool_failures: usize = 0;
    for (run.tools) |*slot| if (slot.*) |*tool| {
        tool_calls += 1;
        tool_failures += @intFromBool(tool.is_error);
    };
    sink.record(classification.level, .@"run.finished", .{
        .task_id = task.durable.id,
        .run_id = run.id,
        .outcome = facts.outcome,
        .cause = facts.cause,
        .origin = classification.origin,
        .interruption = reason,
        .duration_ms = run.elapsed_ms,
        .turns = if (source == .live) @as(?u32, run.agent_turn) else null,
        .tool_calls = @max(tool_calls, run.agent_tool_calls),
        .tool_failures = tool_failures,
        .provider_retries = if (source == .live) @as(?u32, run.provider_retries) else null,
        .permission_asks = if (source == .live) @as(?u32, run.permission_asks) else null,
        .permission_auto_allowed = if (source == .live) @as(?u32, run.permission_auto_allowed) else null,
        .permission_unanswered = if (source == .live) @as(?u32, run.permission_unanswered) else null,
        .process_number = if (reason == .execution_lost and process_for_session != null) process_for_session.?(task.runtime.routeId()) else null,
        .input_tokens = run.usage.input_tokens,
        .output_tokens = run.usage.output_tokens,
        .cache_read_tokens = run.usage.cache_read_input_tokens,
        .phases = phaseTimes(&task.run_phases, run.id),
    });
    if (source == .live and run.observed_budget != null and (run.budget_status == .checkpoint_budget_required or run.budget_stop == .checkpoint_budget_exhausted or run.budget_stop == .checkpoint_resource_limit)) {
        const outcome: enum { budget_required, budget_exhausted, resource_limit } = if (run.budget_status == .checkpoint_budget_required) .budget_required else if (run.budget_stop == .checkpoint_budget_exhausted) .budget_exhausted else .resource_limit;
        sink.record(.info, .@"run.budget_limit", .{
            .task_id = task.durable.id,
            .run_id = run.id,
            .stage = if (run.budget_status == .checkpoint_budget_required) @as(enum { admission, execution }, .admission) else .execution,
            .status = run.budget_status,
            .stop_reason = run.budget_stop,
            .cause = facts.cause,
            .checkpoint_outcome = outcome,
            .host_input_bytes = run.host_input_bytes,
            .durable_usage_bytes = if (run.observed_budget) |obs| @as(?u64, obs.durable_usage_bytes) else null,
            .required_checkpoint_bytes = if (run.observed_budget) |obs| @as(?u64, obs.required_checkpoint_bytes) else null,
        });
    }
    const value = model orelse return;
    const detail = value.detail.view();
    const message = log.ModelErrorMessage.init(detail.message);
    sink.record(classification.level, .@"run.finished_model_error", .{
        .task_id = task.durable.id,
        .run_id = run.id,
        .origin = classification.origin,
        .model_error_category = detail.category,
        .model_error_code = log.ModelErrorTag.init(detail.code),
        .model_error_type = log.ModelErrorTag.init(detail.type),
        .model_error_message = message,
        .model_error_message_redacted = value.host_redacted or message == null or message.?.redacted,
        .model_error_message_truncated = detail.truncated or value.host_truncated or (message != null and message.?.truncated),
        .model_error_message_bytes = detail.message.len,
        .model_error_http_status = detail.http_status,
        .model_error_request_id = if (detail.request_id) |id| log.RequestId.init(id) else null,
        .model_error_retry = detail.retry,
        .model_error_retry_after_ms = detail.retry_after_ms,
        .model_error_attempts = detail.attempts,
        .model_error_source = value.source,
    });
}
