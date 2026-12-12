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
};

/// Why an occurrence's Task Run ended. Schedule stores no copy of it: the
/// projection asks the Task by the occurrence's Task id and outcome, and gets
/// nothing once the Task is gone or its first Run no longer ended that way.
pub const TaskCauseProjection = struct {
    context: ?*const anyopaque,
    cause_fn: *const fn (?*const anyopaque, u64, state.OccurrenceTaskOutcome) ?state.OccurrenceTaskCause,

    fn cause(self: TaskCauseProjection, occurrence: state.Occurrence) ?state.OccurrenceTaskCause {
        if (occurrence.task_id == 0) return null;
        const outcome = occurrence.task_outcome orelse return null;
        if (outcome == .unavailable) return null;
        return self.cause_fn(self.context, occurrence.task_id, outcome);
    }
};

pub fn writeProjection(
    writer: *std.Io.Writer,
    store: *const state.Store,
    text: TextProjection,
    admission: AdmissionProjection,
    causes: TaskCauseProjection,
) Error!void {
    writer.writeByte('[') catch return error.SnapshotTooLarge;
    var count: usize = 0;
    for (store.items) |*entry| {
        const item = &(entry.* orelse continue);
        if (count != 0) writer.writeByte(',') catch
            return error.SnapshotTooLarge;
        count += 1;
        try writeItem(writer, item, text, admission.admission_fn(admission.context, item.bindingView()), causes);
    }
    writer.writeByte(']') catch return error.SnapshotTooLarge;
}

fn writeItem(
    writer: *std.Io.Writer,
    item: *const state.Item,
    text: TextProjection,
    admission: Admission,
    causes: TaskCauseProjection,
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
    writer.print("}},\"sourceGeneration\":\"{d}\",\"protocol\":\"{s}\"}}", .{
        binding.source_generation,
        @tagName(binding.protocol),
    }) catch return error.SnapshotTooLarge;
    writer.print(",\"permissionProfile\":\"{s}\",\"input\":{{\"kind\":\"text\",\"text\":", .{
        @tagName(item.permission_profile),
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
        if (causes.cause(occurrence)) |cause|
            writer.print("\"{s}\"", .{@tagName(cause)}) catch
                return error.SnapshotTooLarge
        else
            writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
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
    };
    const admission: AdmissionProjection = .{ .context = null, .admission_fn = Judged.admission };
    const NoCause = struct {
        fn cause(_: ?*const anyopaque, _: u64, _: state.OccurrenceTaskOutcome) ?state.OccurrenceTaskCause {
            return null;
        }
    };
    const causes: TaskCauseProjection = .{ .context = null, .cause_fn = NoCause.cause };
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
