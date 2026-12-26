//! Pure Product Schedule snapshot derivation.
//!
//! Borrows Schedule state and a callback-scoped text projector. It owns no
//! state, credential material, timer, persistence capability or Task fact.

const std = @import("std");
const state = @import("product_schedule_state");

pub const Error = error{SnapshotTooLarge};

pub const TextProjection = struct {
    context: *const anyopaque,
    write_json_fn: *const fn (
        *const anyopaque,
        *std.Io.Writer,
        []const u8,
    ) Error!void,

    fn writeJson(
        self: TextProjection,
        writer: *std.Io.Writer,
        value: []const u8,
    ) Error!void {
        return self.write_json_fn(self.context, writer, value);
    }
};

/// What the Host judges a binding allows now, published so the Renderer
/// never derives it. Recomputed for every projection, never stored.
pub const Admission = enum { runnable, waiting, signed_out, other_account, model_unavailable, source_changed };

pub const AdmissionProjection = struct {
    context: ?*const anyopaque,
    admission_fn: *const fn (?*const anyopaque, state.Binding) Admission,
    /// The effort the next occurrence uses; null when the model offers none.
    effort_fn: ?*const fn (?*const anyopaque, state.Binding) ?state.ReasoningEffort = null,

    fn effort(self: AdmissionProjection, binding: state.Binding) ?state.ReasoningEffort {
        return (self.effort_fn orelse return null)(self.context, binding);
    }
};

/// What the occurrence's Task says about its Run. Schedule stores no copy:
/// the projection asks the Task by the occurrence's Task id, and gets
/// nothing once the Task is gone.
pub const OccurrenceTaskFacts = struct {
    /// Why the Run ended, while it still ended the way the occurrence
    /// recorded.
    cause: ?state.OccurrenceTaskCause = null,
    /// A step was denied because nobody approved it in time.
    unapproved_steps: bool = false,
    /// The Run is going, and an approval request of it waits on a person.
    awaiting_approval: bool = false,
};

pub const TaskFactsProjection = struct {
    context: ?*const anyopaque,
    facts_fn: *const fn (?*const anyopaque, u64, ?state.OccurrenceTaskOutcome) OccurrenceTaskFacts,

    fn facts(self: TaskFactsProjection, occurrence: state.Occurrence) OccurrenceTaskFacts {
        if (occurrence.task_id == 0 or occurrence.result != .submitted) return .{};
        const outcome = occurrence.task_outcome;
        if (outcome == .unavailable) return .{};
        return self.facts_fn(self.context, occurrence.task_id, outcome);
    }
};

/// The Renderer's name for a plan's stored mode.
fn approvalMode(profile: state.PermissionProfile) []const u8 {
    return switch (profile) {
        .approval_required => "manual",
        .auto_review => "auto_review",
        .full_access => "full_access",
    };
}

pub fn writeProjection(
    writer: *std.Io.Writer,
    store: *const state.Store,
    text: TextProjection,
    admission: AdmissionProjection,
    tasks: TaskFactsProjection,
) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    var count: usize = 0;
    for (store.items) |*entry| {
        const item = &(entry.* orelse continue);
        if (count != 0) writer.writeByte(',') catch
            return error.SnapshotTooLarge;
        count += 1;
        try writeItem(writer, item, text, admission.admission_fn(admission.context, item.bindingView()), admission.effort(item.bindingView()), tasks);
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

fn writeItem(
    writer: *std.Io.Writer,
    item: *const state.Item,
    text: TextProjection,
    admission: Admission,
    reasoning_effort: ?state.ReasoningEffort,
    tasks: TaskFactsProjection,
) Error!void {
    writer.print(
        "{{\"id\":\"{d}\",\"epoch\":\"{d}\",\"title\":",
        .{ item.id, item.epoch },
    ) catch return error.SnapshotTooLarge;
    try text.writeJson(writer, item.title);
    writer.print(
        ",\"titleRedacted\":{},\"enabled\":{},\"health\":\"{s}\",\"failureReason\":",
        .{ item.title_redacted, item.enabled, @tagName(item.health) },
    ) catch return error.SnapshotTooLarge;
    if (item.failure_reason) |reason|
        writer.print("\"{s}\"", .{@tagName(reason)}) catch
            return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.print(",\"admission\":\"{s}\"", .{@tagName(admission)}) catch return error.SnapshotTooLarge;
    writer.writeAll(",\"binding\":") catch return error.SnapshotTooLarge;
    const binding = item.bindingView();
    writer.writeAll("{\"status\":\"bound\",\"modelRef\":{\"sourceId\":") catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, binding.model_ref.source_id);
    writer.writeAll(",\"modelId\":") catch return error.SnapshotTooLarge;
    try text.writeJson(writer, binding.model_ref.model_id);
    writer.print("}},\"sourceGeneration\":\"{d}\",\"protocol\":\"{s}\",\"reasoningEffort\":", .{
        binding.source_generation,
        @tagName(binding.protocol),
    }) catch return error.SnapshotTooLarge;
    if (reasoning_effort) |effort|
        writer.print("\"{s}\"}}", .{@tagName(effort)}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null}") catch return error.SnapshotTooLarge;
    writer.print(",\"approvalMode\":\"{s}\",\"input\":{{\"kind\":\"text\",\"text\":", .{
        approvalMode(item.permission_profile),
    }) catch
        return error.SnapshotTooLarge;
    try text.writeJson(writer, item.input.borrowed());
    writer.print(",\"redacted\":{}}}", .{item.input.redacted}) catch
        return error.SnapshotTooLarge;
    writer.writeAll(",\"recurrence\":") catch return error.SnapshotTooLarge;
    switch (item.recurrence) {
        .calendar => |rule| {
            writer.print("{{\"kind\":\"calendar\",\"startAtUnixSeconds\":\"{d}\",\"timezone\":\"{s}\",\"frequency\":\"{s}\"", .{ rule.start_at_unix_seconds, @tagName(rule.timezone), @tagName(rule.frequency) }) catch return error.SnapshotTooLarge;
            const minute = state.localMinute(rule.timezone, rule.start_at_unix_seconds);
            writer.print(",\"localTime\":\"{d:0>2}:{d:0>2}\"", .{ minute / 60, minute % 60 }) catch return error.SnapshotTooLarge;
            if (rule.frequency == .weekly or rule.frequency == .monthly) {
                writer.writeAll(",\"days\":[") catch return error.SnapshotTooLarge;
                var count: usize = 0;
                for (0..31) |day| {
                    if (rule.selectedDays() & (@as(u32, 1) << @as(u5, @intCast(day))) == 0) continue;
                    if (count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
                    writer.print("{d}", .{day + 1}) catch return error.SnapshotTooLarge;
                    count += 1;
                }
                writer.writeByte(']') catch return error.SnapshotTooLarge;
            }
            writer.writeByte('}') catch return error.SnapshotTooLarge;
        },
        .once => |once| writer.print(
            "{{\"kind\":\"once\",\"atUnixSeconds\":\"{d}\"}}",
            .{once.at_unix_seconds},
        ) catch return error.SnapshotTooLarge,
        .interval => |interval| writer.print(
            "{{\"kind\":\"interval\",\"startAtUnixSeconds\":\"{d}\",\"everySeconds\":\"{d}\"}}",
            .{ interval.start_at_unix_seconds, interval.every_seconds },
        ) catch return error.SnapshotTooLarge,
    }
    writer.writeAll(",\"nextRunAtUnixSeconds\":") catch
        return error.SnapshotTooLarge;
    if (item.next_run_at_unix_seconds) |next|
        writer.print("\"{d}\"", .{next}) catch return error.SnapshotTooLarge
    else
        writer.writeAll("null") catch return error.SnapshotTooLarge;
    writer.writeAll(",\"occurrences\":[") catch return error.SnapshotTooLarge;
    for (item.occurrences(), 0..) |occurrence, index| {
        if (index != 0) writer.writeByte(',') catch
            return error.SnapshotTooLarge;
        writer.print(
            "{{\"plannedAtUnixSeconds\":\"{d}\",\"triggeredAtUnixSeconds\":\"{d}\",\"source\":\"{s}\",\"result\":\"{s}\",\"taskId\":",
            .{
                occurrence.planned_at_unix_seconds,
                occurrence.triggered_at_unix_seconds,
                @tagName(occurrence.source),
                @tagName(occurrence.result),
            },
        ) catch return error.SnapshotTooLarge;
        if (occurrence.task_id == 0)
            writer.writeAll("null") catch return error.SnapshotTooLarge
        else
            writer.print("\"{d}\"", .{occurrence.task_id}) catch
                return error.SnapshotTooLarge;
        writer.writeAll(",\"reason\":") catch return error.SnapshotTooLarge;
        if (occurrence.reason) |reason|
            writer.print("\"{s}\"", .{@tagName(reason)}) catch
                return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"taskOutcome\":") catch
            return error.SnapshotTooLarge;
        if (occurrence.task_outcome) |outcome|
            writer.print("\"{s}\"", .{@tagName(outcome)}) catch
                return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeAll(",\"taskCause\":") catch
            return error.SnapshotTooLarge;
        const facts = tasks.facts(occurrence);
        if (facts.cause) |cause|
            writer.print("\"{s}\"", .{@tagName(cause)}) catch
                return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.print(",\"unapprovedSteps\":{},\"awaitingApproval\":{}}}", .{ facts.unapproved_steps, facts.awaiting_approval }) catch
            return error.SnapshotTooLarge;
    }
    writer.writeAll("]}") catch return error.SnapshotTooLarge;
}

test "Renderer projection includes calendar and legacy recurrence definitions" {
    var store = try state.Store.init(std.testing.allocator, .{ .max_items = 5, .max_projection_bytes = 8192 });
    defer store.deinit();
    for (0..5) |index| {
        _ = try store.create(.{
            .title = "Schedule",
            .binding = .{ .model_ref = .{ .source_id = "metask", .model_id = "fixture-model" }, .source_generation = index + 1, .protocol = .openai_chat_completions },
            .permission_profile = .approval_required,
            .input = "Inspect",
            .recurrence = switch (index) {
                1 => .{ .once = .{ .at_unix_seconds = 2000 } },
                3 => .{ .interval = .{ .start_at_unix_seconds = 2000, .every_seconds = 3600 } },
                else => .{ .calendar = .{ .start_at_unix_seconds = 2000, .timezone = .@"Asia/Shanghai", .frequency = switch (index) {
                    0 => .monthly,
                    2 => .yearly,
                    else => .daily,
                } } },
            },
        }, 1000);
    }
    const Text = struct {
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) Error!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
    };
    // Each definition answers differently, so the shared fixture carries the
    // Renderer's whole vocabulary but `source_changed`.
    const Judged = struct {
        fn admission(_: ?*const anyopaque, binding: state.Binding) Admission {
            return @enumFromInt(binding.source_generation - 1);
        }
        fn effort(_: ?*const anyopaque, binding: state.Binding) ?state.ReasoningEffort {
            return if (binding.source_generation == 1) null else @enumFromInt(binding.source_generation - 1);
        }
    };
    const admission: AdmissionProjection = .{ .context = null, .admission_fn = Judged.admission, .effort_fn = Judged.effort };
    const NoFacts = struct {
        fn facts(_: ?*const anyopaque, _: u64, _: ?state.OccurrenceTaskOutcome) OccurrenceTaskFacts {
            return .{};
        }
    };
    const causes: TaskFactsProjection = .{ .context = null, .facts_fn = NoFacts.facts };
    var context: u8 = 0;
    const text: TextProjection = .{ .context = &context, .write_json_fn = Text.write };
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeProjection(&writer, &store, text, admission, causes);
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, @embedFile("renderer_projection.fixture"), "\r\n"), writer.buffered());
    for ([_]u64{ 1, 3, 5 }) |id| {
        try std.testing.expectEqual(state.TimeZone.@"Asia/Shanghai", store.find(id).?.recurrence.calendar.timezone);
        try std.testing.expectEqual(@as(?u64, 2000), store.find(id).?.next_run_at_unix_seconds);
    }
    try store.delete(2, 1);
    try store.delete(4, 1);
    writer = std.Io.Writer.fixed(&buffer);
    try writeProjection(&writer, &store, text, admission, causes);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"kind\":\"calendar\"") != null);
}

test "an occurrence says what its Task says: a step nobody approved once done, a wait on a person while running" {
    var store = try state.Store.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 });
    defer store.deinit();
    const id = try store.create(.{
        .title = "Report",
        .binding = .{ .model_ref = .{ .source_id = "metask", .model_id = "fixture-model" }, .source_generation = 1, .protocol = .openai_chat_completions },
        .permission_profile = .auto_review,
        .input = "Inspect",
        .recurrence = .{ .interval = .{ .start_at_unix_seconds = 2000, .every_seconds = 3600 } },
    }, 1000);
    const item = store.find(id).?;
    try store.claim(item, 2000, 2001, .timer);
    try store.finalizeClaimSubmitted(item, 2000, .timer, 7);
    try store.finalizeOccurrenceTask(item, 2000, .timer, 7, .completed);
    try store.claim(item, 5600, 5601, .timer);
    try store.finalizeClaimSubmitted(item, 5600, .timer, 8);
    const Tasks = struct {
        fn facts(_: ?*const anyopaque, task_id: u64, outcome: ?state.OccurrenceTaskOutcome) OccurrenceTaskFacts {
            return switch (task_id) {
                7 => .{ .unapproved_steps = outcome == .completed },
                8 => .{ .awaiting_approval = outcome == null },
                else => unreachable,
            };
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) Error!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
        fn admission(_: ?*const anyopaque, _: state.Binding) Admission {
            return .runnable;
        }
    };
    var context: u8 = 0;
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try writeProjection(
        &writer,
        &store,
        .{ .context = &context, .write_json_fn = Tasks.write },
        .{ .context = null, .admission_fn = Tasks.admission },
        .{ .context = null, .facts_fn = Tasks.facts },
    );
    const json = writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, json, "\"approvalMode\":\"auto_review\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"taskId\":\"7\",\"reason\":null,\"taskOutcome\":\"completed\",\"taskCause\":null,\"unapprovedSteps\":true,\"awaitingApproval\":false}") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"taskId\":\"8\",\"reason\":null,\"taskOutcome\":null,\"taskCause\":null,\"unapprovedSteps\":false,\"awaitingApproval\":true}") != null);
}
