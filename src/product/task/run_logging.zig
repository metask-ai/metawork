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
        .timeout, .connection => .environment,
        .context_window, .output_limit => .user,
        .invalid_request, .not_found => .internal,
        .unknown => .unknown,
    };
}

const Classification = struct { level: log.Level, origin: ?log.Origin };

fn classify(facts: state.ProductTerminalFacts, reason: Interruption, model: ?*const state.RunModelError) Classification {
    if (facts.outcome == .completed) return .{ .level = .info, .origin = null };
    if (facts.outcome == .stopped and facts.cause == .permission_required) return .{ .level = .info, .origin = null };
    const cause = facts.cause orelse return .{ .level = .@"error", .origin = .unknown };
    const origin: log.Origin = switch (cause) {
        .session_close => if (reason == .execution_lost) .unknown else .user,
        .app_shutdown, .user_cancel, .approval_mode_change, .account_logout, .edit_and_rerun => .user,
        .image_input_unsupported, .stale_catalog, .skill_not_found, .invalid_skill_arguments, .skill_unavailable, .skill_policy_violation, .permission_required => .user,
        .provider_failure => if (model) |value| providerOrigin(value.detail.category) else .unknown,
        .agent_failure, .dependency_contract_failure, .event_pipeline_failure, .event_payload_too_large, .queue_capacity_failure, .ui_pipeline_failure => .internal,
        // The terminal cannot identify why a tool failed or a deadline expired.
        .tool_failure, .timeout => .unknown,
        // Core configuration budgets (including checkpoints and catalogs).
        .resource_limit => .internal,
    };
    const normal = switch (facts.outcome) {
        .interrupted => reason == .task_close or reason == .app_shutdown,
        .stopped, .cancelled => switch (cause) {
            .user_cancel, .approval_mode_change, .account_logout, .edit_and_rerun => true,
            else => false,
        },
        else => false,
    };
    return .{ .level = if (normal) .info else .@"error", .origin = origin };
}

pub fn finished(sink: log.Sink, task: *const state.Task, run: *const state.RunRecord, source: Finalization, process_for_session: ?*const fn (u64) ?u32) void {
    const facts = state.productTerminalFacts(run).?;
    const reason: Interruption = if (source == .history_load) .previous_exit else interruption(run, facts.cause);
    const model = run.terminal_payload.model_error;
    const classification = classify(facts, reason, model);
    var tool_calls: usize = 0;
    var tool_failures: usize = 0;
    for (run.tools) |*slot| if (slot.*) |*tool| {
        tool_calls += 1;
        tool_failures += @intFromBool(tool.is_error);
    };
    const base = .{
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
        .input_tokens = run.usage.input_tokens,
        .output_tokens = run.usage.output_tokens,
        .cache_read_tokens = run.usage.cache_read_input_tokens,
    };
    if (reason == .execution_lost) {
        const number = if (process_for_session) |resolve| resolve(task.runtime.routeId()) else null;
        sink.record(classification.level, .@"run.finished", withFields(base, .{ .process_number = number }));
        // The six model fields would take this record past the 20-field cap.
        if (model) |value| sink.record(classification.level, .@"run.finished_model_error", withFields(.{
            .task_id = base.task_id,
            .run_id = base.run_id,
            .origin = classification.origin,
        }, modelFields(value)));
    } else if (model) |value| {
        sink.record(classification.level, .@"run.finished", withFields(base, modelFields(value)));
    } else {
        sink.record(classification.level, .@"run.finished", base);
    }
}

const ModelFields = struct {
    model_error_category: agent.ModelError.Category,
    model_error_http_status: ?u16,
    model_error_request_id: ?log.RequestId,
    model_error_retry: agent.ModelError.Retry,
    model_error_attempts: u32,
    model_error_source: ?state.RunModelError.Source,
};

fn modelFields(value: *const state.RunModelError) ModelFields {
    const detail = value.detail.view();
    return .{
        .model_error_category = detail.category,
        .model_error_http_status = detail.http_status,
        .model_error_request_id = if (detail.request_id) |id| log.RequestId.init(id) else null,
        .model_error_retry = detail.retry,
        .model_error_attempts = detail.attempts,
        .model_error_source = value.source,
    };
}

// Keep optional groups flat on the wire. The Sink checks the types and field
// count of the resulting struct just as it does for a single struct literal.
fn Joined(comptime A: type, comptime B: type) type {
    const names = std.meta.fieldNames(A) ++ std.meta.fieldNames(B);
    var types: [names.len]type = undefined;
    for (names, 0..) |name, i| types[i] = @FieldType(if (i < std.meta.fields(A).len) A else B, name);
    return @Struct(.auto, null, names, &types, &@splat(.{}));
}

fn withFields(base: anytype, details: anytype) Joined(@TypeOf(base), @TypeOf(details)) {
    var fields: Joined(@TypeOf(base), @TypeOf(details)) = undefined;
    inline for (.{ base, details }) |group| {
        inline for (comptime std.meta.fieldNames(@TypeOf(group))) |name| @field(fields, name) = @field(group, name);
    }
    return fields;
}
