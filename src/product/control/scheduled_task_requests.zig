//! Product Control's part in a Run's ManageScheduledTasks calls, and the one
//! way in and out for its SeparateTask calls (`separate_tasks.zig`)
//! (docs/product-architecture.md): the box Runs' callbacks put calls in,
//! which never waits for the main thread; the main thread's answers, made
//! through the same Control entries the Scheduled Tasks page uses; and what
//! a call waiting on a card or the reviewer shows, worked out by the same
//! `plan` and handed to its Task by value.
//!
//! Schedule owns the plans and every rule about them; the Agent contract
//! owns the tool's text. Control reads Schedule's facts, calls its entries
//! and translates between the two vocabularies.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const agent = @import("metawork_agent_contract");
pub const tool = agent.scheduled_tasks;
const product_schedule = @import("metawork_product_schedule");
const product_task = @import("metawork_product_task");
const models_contract = @import("metawork_product_models_contract");
const separate_tasks = @import("separate_tasks.zig");

const ItemView = product_schedule.Runtime.ItemView;
const Zone = product_schedule.TimeZone;
const ApprovalMode = control.ApprovalMode;
const RunFacts = product_task.Runtime.ScheduledTasksRun;

/// Calls waiting for the main thread. A Session has at most one waiting
/// call, so a full box means that many Sessions are calling at once.
pub const capacity = 16;
/// How much of an instruction a card shows; the whole request stays in
/// its details.
const card_instruction_bytes = 16 * 1024;

pub const Call = struct {
    task_id: u64,
    run_id: u64,
    generation: u64,
    request_id: u64,
    arguments: tool.OwnedBytes,
};

pub const Mailbox = struct {
    allocator: std.mem.Allocator,
    notifier: control.ChangeNotifier = .{},
    io: ?std.Io = null,
    mutex: std.Io.Mutex = .init,
    closed: bool = false,
    calls: [capacity]Call = undefined,
    len: usize = 0,

    pub fn input(self: *Mailbox, io: std.Io) agent.ScheduledTasksInput {
        if (self.io == null) self.io = io;
        return .{ .context = self, .allocator = self.allocator, .submit_fn = submit };
    }

    // guard: owner-callback
    fn submit(raw: *anyopaque, run: tool.RunIdentity, submission: tool.Submission) tool.Submitted {
        const self: *Mailbox = @ptrCast(@alignCast(raw));
        if (run.task_id == 0 or run.run_id == 0 or run.generation == 0) return .cancelled;
        {
            // The main thread holds the lock only to copy what is queued.
            self.mutex.lockUncancelable(self.io.?);
            defer self.mutex.unlock(self.io.?);
            if (self.closed) return .unavailable;
            if (self.len == capacity) return .busy;
            self.calls[self.len] = .{
                .task_id = run.task_id,
                .run_id = run.run_id,
                .generation = run.generation,
                .request_id = submission.request_id,
                .arguments = submission.arguments,
            };
            self.len += 1;
        }
        _ = self.notifier.notify();
        return .queued;
    }

    pub fn take(self: *Mailbox, io: std.Io, buffer: *[capacity]Call) []Call {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const count = self.len;
        @memcpy(buffer[0..count], self.calls[0..count]);
        self.len = 0;
        return buffer[0..count];
    }

    /// No call is taken after this; queued ones are dropped, and their
    /// Sessions stop waiting when the Agent Runtime shuts down.
    pub fn close(self: *Mailbox, io: std.Io) void {
        var buffer: [capacity]Call = undefined;
        self.mutex.lockUncancelable(io);
        self.closed = true;
        const count = self.len;
        @memcpy(buffer[0..count], self.calls[0..count]);
        self.len = 0;
        self.mutex.unlock(io);
        for (buffer[0..count]) |*call| call.arguments.deinit();
    }

    /// Every callback has been joined.
    pub fn deinit(self: *Mailbox) void {
        for (self.calls[0..self.len]) |*call| call.arguments.deinit();
        self.len = 0;
        self.closed = true;
    }
};

/// Answers every queued call. Each answer goes to the Session that waits
/// for it; one nobody waits for any more is dropped there.
pub fn serve(self: *Runtime) void {
    var buffer: [capacity]Call = undefined;
    const calls = self.scheduled_task_requests.take(self.io, &buffer);
    if (calls.len == 0) return;
    var unavailable: [256]u8 = undefined;
    const result = self.allocator.alloc(u8, tool.max_result_bytes) catch null;
    defer if (result) |bytes| self.allocator.free(bytes);
    for (calls) |*call| {
        defer call.arguments.deinit();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var writer = std.Io.Writer.fixed(result orelse &unavailable);
        // Its arguments were decoded as this tool's before they were sent.
        if (separate_tasks.respond(self, arena.allocator(), call, result != null) catch agent.separate_task.Outcome{ .refused = .unavailable }) |outcome| {
            const reason = agent.separate_task.Refusal.unavailable.result();
            const written = if (agent.separate_task.writeResult(&writer, outcome)) |_| writer.buffered() else |_| reason;
            self.task_runtime.answerScheduledTasks(call.task_id, call.run_id, call.request_id, outcome != .refused and written.ptr != reason.ptr, written);
            continue;
        }
        const outcome = respond(self, arena.allocator(), call) catch refused(.unavailable);
        write(&writer, outcome) catch {
            writer = std.Io.Writer.fixed(&unavailable);
            tool.writeResult(&writer, refused(.unavailable)) catch unreachable;
        };
        self.task_runtime.answerScheduledTasks(call.task_id, call.run_id, call.request_id, outcome.succeeded(), writer.buffered());
    }
}

/// A list that does not fit ends early, at a whole task.
fn write(writer: *std.Io.Writer, outcome: tool.Outcome) std.Io.Writer.Error!void {
    if (outcome != .listed) return tool.writeResult(writer, outcome);
    var count = outcome.listed.len;
    while (true) : (count -= 1) {
        writer.end = 0;
        if (tool.writeResult(writer, .{ .listed = outcome.listed[0..count] })) |_| return else |err| if (count == 0) return err;
    }
}

fn refused(reason: tool.Refusal) tool.Outcome {
    return .{ .refused = .{ .reason = reason } };
}

/// What a call comes to before anything changes: the card shows it, the
/// reviewer is told it, and the answer carries it out.
const Plan = union(enum) {
    invalid: tool.Problem,
    refused: struct { reason: tool.Refusal, attention: ?tool.Attention = null },
    list,
    create: struct {
        input: control.ScheduledTaskDefinitionInput,
        zone: Zone,
        first_run: u64,
    },
    content: struct {
        view: ItemView,
        input: control.ScheduledTaskDefinitionInput,
        changed: tool.Changed,
        /// When the plan's rule changes, its zone and first run.
        zone: ?Zone,
        next_run: ?u64,
    },
    pause: struct { view: ItemView, paused: bool },
    delete: ItemView,
};

fn rank(mode: ApprovalMode) u2 {
    return switch (mode) {
        .manual => 0,
        .auto_review => 1,
        .full_access => 2,
    };
}

fn modeOf(profile: product_schedule.PermissionProfile) ApprovalMode {
    return switch (profile) {
        .approval_required => .manual,
        .auto_review => .auto_review,
        .full_access => .full_access,
    };
}

fn plan(self: *Runtime, a: std.mem.Allocator, run: RunFacts, request: tool.Request) std.mem.Allocator.Error!Plan {
    switch (request) {
        .list => return .list,
        .create => |value| {
            if (self.schedule.itemViews(try a.alloc(ItemView, self.schedule.capacity())).len >= self.schedule.capacity())
                return .{ .refused = .{ .reason = .limit_reached } };
            const zone = if (value.timezone) |name|
                std.meta.stringToEnum(Zone, name) orelse return .{ .invalid = .timezone }
            else
                self.system_time_zone.zone() orelse return .{ .refused = .{ .reason = .timezone_unknown } };
            const selection = selectionFor(self, run.source_id, run.model_id) orelse return .{ .refused = .{ .reason = .model_unavailable } };
            var input: control.ScheduledTaskDefinitionInput = .{
                .title = try a.dupe(u8, value.title),
                .model_selection = .{
                    .target = .{ .source_id = try a.dupe(u8, selection.target.source_id), .model_id = try a.dupe(u8, selection.target.model_id) },
                    .expected_source_generation = selection.expected_source_generation,
                    .expected_catalog_generation = selection.expected_catalog_generation,
                },
                .input = try a.dupe(u8, value.instruction),
                .approval_mode = run.cap,
                .timezone = zone,
                .reasoning_effort = .{ .run = run.reasoning_effort },
            };
            const first_run = switch (timing(self, value.schedule, zone)) {
                .refused => |reason| return .{ .refused = .{ .reason = reason } },
                .absolute => |recurrence| first: {
                    input.recurrence = recurrence;
                    break :first (recurrence.firstAtOrAfter(self.schedule.now() orelse 0) catch null) orelse
                        return .{ .refused = .{ .reason = .passed } };
                },
                .local => |local| first: {
                    input.local_recurrence = local;
                    const resolved = local.resolve(self.schedule.now() orelse return .{ .refused = .{ .reason = .save_failed } }, null) catch
                        return .{ .refused = .{ .reason = .passed } };
                    break :first resolved.calendar.start_at_unix_seconds;
                },
            };
            return .{ .create = .{ .input = input, .zone = zone, .first_run = first_run } };
        },
        .update => |value| {
            const view = self.schedule.itemView(value.target.id) orelse return .{ .refused = .{ .reason = .not_found } };
            if (view.epoch != value.target.revision) return .{ .refused = .{ .reason = .changed } };
            const mode = modeOf(view.permission_profile);
            switch (value.change) {
                .paused => |paused| {
                    if (!paused) {
                        // Pausing never widens what this conversation can
                        // do; resuming a wider plan would.
                        if (rank(mode) > rank(run.cap)) return .{ .refused = .{ .reason = .too_wide } };
                        if (view.health == .needs_attention)
                            return .{ .refused = .{ .reason = .needs_attention, .attention = attentionOf(self, view) } };
                        const now = self.schedule.now() orelse return .{ .refused = .{ .reason = .save_failed } };
                        if ((view.recurrence.firstAtOrAfter(now) catch null) == null) return .{ .refused = .{ .reason = .no_future_run } };
                    }
                    return .{ .pause = .{ .view = view, .paused = paused } };
                },
                .content => |content| {
                    if (rank(mode) > rank(run.cap)) return .{ .refused = .{ .reason = .too_wide } };
                    var input: control.ScheduledTaskDefinitionInput = .{
                        .title = try a.dupe(u8, content.title orelse view.title),
                        .model_selection = null,
                        .input = try a.dupe(u8, content.instruction orelse view.input),
                        .approval_mode = mode,
                        .timezone = view.timezone,
                    };
                    var zone: ?Zone = null;
                    var next_run: ?u64 = null;
                    if (content.schedule) |schedule| {
                        const chosen = if (content.timezone) |name|
                            std.meta.stringToEnum(Zone, name) orelse return .{ .invalid = .timezone }
                        else
                            view.timezone orelse self.system_time_zone.zone() orelse return .{ .refused = .{ .reason = .timezone_unknown } };
                        zone = chosen;
                        switch (timing(self, schedule, chosen)) {
                            .refused => |reason| return .{ .refused = .{ .reason = reason } },
                            .absolute => |recurrence| {
                                input.recurrence = recurrence;
                                next_run = (recurrence.firstAtOrAfter(self.schedule.now() orelse 0) catch null) orelse
                                    return .{ .refused = .{ .reason = .passed } };
                            },
                            .local => |local| {
                                input.local_recurrence = local;
                                const resolved = local.resolve(self.schedule.now() orelse return .{ .refused = .{ .reason = .save_failed } }, null) catch
                                    return .{ .refused = .{ .reason = .passed } };
                                next_run = resolved.calendar.start_at_unix_seconds;
                            },
                        }
                    } else input.recurrence = view.recurrence;
                    return .{ .content = .{
                        .view = view,
                        .input = input,
                        .changed = .{ .title = content.title != null, .instruction = content.instruction != null, .schedule = content.schedule != null },
                        .zone = zone,
                        .next_run = next_run,
                    } };
                },
            }
        },
        .delete => |target| {
            const view = self.schedule.itemView(target.id) orelse return .{ .refused = .{ .reason = .not_found } };
            if (view.epoch != target.revision) return .{ .refused = .{ .reason = .changed } };
            return .{ .delete = view };
        },
    }
}

const Timing = union(enum) {
    refused: tool.Refusal,
    absolute: product_schedule.Recurrence,
    local: product_schedule.LocalRecurrence,
};

/// A schedule as the model sent it, in `zone`, as the page would submit
/// it: a calendar rule by its local time, the others as instants.
fn timing(self: *Runtime, schedule: tool.Schedule, zone: Zone) Timing {
    const minute = schedule.minute orelse 0;
    switch (schedule.kind) {
        .daily, .weekly, .monthly => return .{ .local = .{
            .timezone = zone,
            .minute = minute,
            .frequency = switch (schedule.kind) {
                .daily => .daily,
                .weekly => .weekly,
                else => .monthly,
            },
            .days = switch (schedule.kind) {
                .weekly => schedule.weekdays,
                .monthly => schedule.days,
                else => 0,
            },
        } },
        .once => {
            const date = schedule.date.?;
            const at = product_schedule.localInstant(zone, date.year, date.month, date.day, minute) orelse return .{ .refused = .no_such_time };
            const now = self.schedule.now() orelse return .{ .refused = .save_failed };
            if (at <= now) return .{ .refused = .passed };
            return .{ .absolute = .{ .once = .{ .at_unix_seconds = at } } };
        },
        .interval => {
            const start = if (schedule.date) |date|
                product_schedule.localInstant(zone, date.year, date.month, date.day, minute) orelse return .{ .refused = .no_such_time }
            else
                (self.schedule.now() orelse return .{ .refused = .save_failed }) + schedule.every_seconds;
            return .{ .absolute = .{ .interval = .{ .start_at_unix_seconds = start, .every_seconds = schedule.every_seconds } } };
        },
    }
}

pub fn selectionFor(self: *Runtime, source_id: []const u8, model_id: []const u8) ?control.NewTaskModelSelectionInput {
    const models = self.modelsView();
    for (models.providers) |provider| if (std.mem.eql(u8, provider.id, source_id)) return .{
        .target = .{ .source_id = source_id, .model_id = model_id },
        .expected_source_generation = provider.source_generation,
        .expected_catalog_generation = provider.catalog_generation,
    };
    for (models.custom_providers) |provider| if (std.mem.eql(u8, provider.id, source_id)) return .{
        .target = .{ .source_id = source_id, .model_id = model_id },
        .expected_source_generation = provider.source_generation,
        .expected_catalog_generation = provider.catalog_generation,
    };
    return null;
}

fn modelName(self: *Runtime, a: std.mem.Allocator, model: models_contract.ModelRef) std.mem.Allocator.Error![]const u8 {
    const models = self.modelsView();
    for (models.providers) |provider| if (std.mem.eql(u8, provider.id, model.source_id)) for (provider.models) |entry| {
        if (std.mem.eql(u8, entry.id, model.model_id) and entry.display_name.len != 0) return a.dupe(u8, entry.display_name);
    };
    for (models.custom_providers) |provider| if (std.mem.eql(u8, provider.id, model.source_id)) for (provider.models) |entry| {
        if (std.mem.eql(u8, entry.id, model.model_id) and entry.display_name.len != 0) return a.dupe(u8, entry.display_name);
    };
    return a.dupe(u8, model.model_id);
}

/// `value` as the Scheduled Tasks page shows it: known credentials hidden.
pub fn projected(self: *Runtime, a: std.mem.Allocator, value: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const text = self.liveViewText();
    text.writeJson(&out.writer, value) catch return error.OutOfMemory;
    return std.json.parseFromSliceLeaky([]const u8, a, out.written(), .{ .allocate = .alloc_always }) catch error.OutOfMemory;
}

fn itemSchedule(recurrence: product_schedule.Recurrence, zone: Zone) tool.ItemSchedule {
    switch (recurrence) {
        .once => |once| {
            const parts = product_schedule.localParts(zone, once.at_unix_seconds);
            return .{ .kind = .once, .date = .{ .year = parts.year, .month = parts.month, .day = parts.day }, .minute = parts.minute };
        },
        .interval => |interval| {
            const parts = product_schedule.localParts(zone, interval.start_at_unix_seconds);
            return .{ .kind = .interval, .date = .{ .year = parts.year, .month = parts.month, .day = parts.day }, .minute = parts.minute, .every_seconds = interval.every_seconds };
        },
        .calendar => |rule| {
            const parts = product_schedule.localParts(rule.timezone, rule.start_at_unix_seconds);
            return switch (rule.frequency) {
                .daily => .{ .kind = .daily, .minute = parts.minute },
                .weekly => .{ .kind = .weekly, .minute = parts.minute, .weekdays = rule.selectedDays() },
                .monthly => .{ .kind = .monthly, .minute = parts.minute, .days = rule.selectedDays() },
                .hourly => .{ .kind = .hourly, .minute = parts.minute },
                .yearly => .{ .kind = .yearly, .date = .{ .year = parts.year, .month = parts.month, .day = parts.day }, .minute = parts.minute },
            };
        },
    }
}

fn localTime(zone: Zone, instant: u64) tool.LocalTime {
    const parts = product_schedule.localParts(zone, instant);
    return .{ .date = .{ .year = parts.year, .month = parts.month, .day = parts.day }, .minute = parts.minute, .offset_seconds = parts.offset_seconds };
}

/// The zone a plan's times are shown in: its own, else the system's.
fn shownZone(self: *Runtime, view: ItemView) Zone {
    return view.timezone orelse self.system_time_zone.zone() orelse .UTC;
}

fn attentionOf(self: *Runtime, view: ItemView) ?tool.Attention {
    if (view.health == .needs_attention) return if (view.failure_reason) |reason| switch (reason) {
        .execution_changed => .model_unavailable,
        .workspace_unavailable => .workspace_unavailable,
        else => .other,
    } else .other;
    if (view.health != .ready or !view.enabled) return null;
    const authority = self.scheduleAuthority();
    return switch (authority.binding().admit(view.binding)) {
        .hold => |hold| switch (hold) {
            .signed_out => .signed_out,
            .other_account => .other_account,
        },
        .skip, .stop => .model_unavailable,
        .run, .wait, .catalog_loading => null,
    };
}

fn modelItem(self: *Runtime, a: std.mem.Allocator, view: ItemView, cap: ApprovalMode) std.mem.Allocator.Error!tool.Item {
    const zone = shownZone(self, view);
    const mode = modeOf(view.permission_profile);
    return .{
        .id = view.id,
        .revision = view.epoch,
        .title = try projected(self, a, view.title),
        .instruction = try projected(self, a, view.input),
        .schedule = itemSchedule(view.recurrence, zone),
        .timezone = if (view.timezone) |own| @tagName(own) else null,
        .next_run = if (view.next_run_at_unix_seconds) |next| localTime(zone, next) else null,
        .state = switch (view.health) {
            .ready => if (view.enabled) .active else .paused,
            .paused => .paused,
            .needs_attention => .attention,
            .completed => .finished,
        },
        .attention = attentionOf(self, view),
        .approval_mode = switch (mode) {
            .manual => .manual,
            .auto_review => .auto_review,
            .full_access => .full_access,
        },
        .model = try modelName(self, a, view.binding.model_ref),
        .editable_here = rank(mode) <= rank(cap),
    };
}

fn respond(self: *Runtime, a: std.mem.Allocator, call: *const Call) std.mem.Allocator.Error!tool.Outcome {
    var problem: tool.Problem = .malformed;
    const parsed = tool.parse(a, call.arguments.bytes, &problem) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Invalid => .{ .invalid = problem },
    };
    const run = self.task_runtime.scheduledTasksRun(call.task_id, call.run_id) orelse return refused(.cancelled);
    if (!run.interactive) return refused(.not_available);
    if (run.stopping or self.shutting_down) return refused(.cancelled);
    return perform(self, a, run, parsed.request);
}

/// Carries out one decoded call for the Run `run` describes.
pub fn perform(self: *Runtime, a: std.mem.Allocator, run: RunFacts, request: tool.Request) std.mem.Allocator.Error!tool.Outcome {
    switch (try plan(self, a, run, request)) {
        .invalid => |value| return .{ .invalid = value },
        .refused => |value| return .{ .refused = .{ .reason = value.reason, .attention = value.attention, .limit = @intCast(self.schedule.capacity()) } },
        .list => {
            const views = self.schedule.itemViews(try a.alloc(ItemView, self.schedule.capacity()));
            const items = try a.alloc(tool.Item, views.len);
            for (views, items) |view, *item| item.* = try modelItem(self, a, view, run.cap);
            return .{ .listed = items };
        },
        .create => |value| {
            const id = self.createScheduledTask(value.input) catch |err| return refusedFor(self, err);
            const view = self.schedule.itemView(id) orelse return refused(.unavailable);
            return .{ .created = try modelItem(self, a, view, run.cap) };
        },
        .content => |value| {
            const before: tool.Before = .{
                .title = if (value.changed.title) try projected(self, a, value.view.title) else null,
                .schedule = if (value.changed.schedule) itemSchedule(value.view.recurrence, shownZone(self, value.view)) else null,
                .timezone = if (value.changed.schedule) (if (value.view.timezone) |zone| @tagName(zone) else null) else null,
            };
            self.updateScheduledTask(value.view.id, value.view.epoch, value.input) catch |err| return refusedFor(self, err);
            const view = self.schedule.itemView(value.view.id) orelse return refused(.unavailable);
            return .{ .updated = .{ .changed = value.changed, .before = before, .task = try modelItem(self, a, view, run.cap) } };
        },
        .pause => |value| {
            _ = self.setScheduledTaskEnabled(value.view.id, value.view.epoch, !value.paused) catch |err| return refusedFor(self, err);
            const view = self.schedule.itemView(value.view.id) orelse return refused(.unavailable);
            return .{ .updated = .{ .changed = .{ .paused = true }, .before = .{}, .task = try modelItem(self, a, view, run.cap) } };
        },
        .delete => |view| {
            const title = try projected(self, a, view.title);
            self.deleteScheduledTask(view.id, view.epoch) catch |err| return refusedFor(self, err);
            return .{ .deleted = .{ .id = view.id, .title = title } };
        },
    }
}

/// Schedule's and Control's refusals in the tool's words.
fn refusedFor(self: *Runtime, err: control.Error) tool.Outcome {
    const reason: tool.Refusal = switch (err) {
        error.ScheduledTaskCapacity => .limit_reached,
        error.UnknownScheduledTask => .not_found,
        error.ScheduledTaskEpochMismatch => .changed,
        error.ScheduledTaskNeedsAttention => .needs_attention,
        error.InvalidSchedule => .passed,
        error.ModelSelectionChanged => .model_unavailable,
        error.ExecutionUnavailable => .signed_out,
        error.WorkspaceUnavailable => .workspace_unavailable,
        error.ExecutorShuttingDown => .cancelled,
        error.InvalidTaskTitle => return .{ .invalid = .title },
        error.InvalidScheduledTaskInput => return .{ .invalid = .instruction },
        error.ScheduleTimerUnavailable,
        error.ScheduledTaskPersistenceUnavailable,
        error.ScheduledTaskPersistenceFailed,
        error.ScheduledTaskPersistenceOutcomeUnknown,
        => .save_failed,
        else => .unavailable,
    };
    return .{ .refused = .{ .reason = reason, .limit = @intCast(self.schedule.capacity()) } };
}

// ---------------------------------------------------------------------------
// What a waiting call's card and the reviewer show.

/// Writes the preview of every ManageScheduledTasks or SeparateTask request
/// that waits on a card or the reviewer and has none yet. True when a card
/// changed.
pub fn attachPreviews(self: *Runtime) bool {
    var buffer: [8]product_task.Runtime.ScheduledTasksPreviewWanted = undefined;
    const wanted = self.task_runtime.scheduledTasksPreviewsWanted(&buffer);
    var changed = false;
    for (wanted) |call| {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var presentation: std.Io.Writer.Allocating = .init(a);
        var facts: std.Io.Writer.Allocating = .init(a);
        (if (call.separate) separate_tasks.writePreview(self, a, call, &presentation.writer) else writePreview(self, a, call, &presentation.writer, &facts.writer)) catch continue;
        changed = (self.task_runtime.attachScheduledTasksPreview(call.task_id, call.run_id, call.request_id, presentation.written(), facts.written()) catch false) or changed;
    }
    return changed;
}

const PreviewError = std.mem.Allocator.Error || std.Io.Writer.Error;

fn writePreview(self: *Runtime, a: std.mem.Allocator, call: product_task.Runtime.ScheduledTasksPreviewWanted, card: *std.Io.Writer, facts: *std.Io.Writer) PreviewError!void {
    var problem: tool.Problem = .malformed;
    const parsed = tool.parse(a, call.arguments, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return writeProblem(card, facts, null, problem.sentence()),
    };
    const action = std.meta.activeTag(parsed.request);
    const run = self.task_runtime.scheduledTasksRun(call.task_id, call.run_id) orelse
        return writeRefusal(card, facts, action, .cancelled, @intCast(self.schedule.capacity()));
    if (!run.interactive) return writeRefusal(card, facts, action, .not_available, @intCast(self.schedule.capacity()));
    return writePlanPreview(self, a, run, parsed.request, card, facts);
}

/// What the card and the reviewer show for one decoded call of `run`.
pub fn writePlanPreview(self: *Runtime, a: std.mem.Allocator, run: RunFacts, request: tool.Request, card: *std.Io.Writer, facts: *std.Io.Writer) PreviewError!void {
    const action = std.meta.activeTag(request);
    const text = self.liveViewText();
    switch (try plan(self, a, run, request)) {
        .invalid => |value| try writeProblem(card, facts, action, value.sentence()),
        .refused => |value| try writeRefusal(card, facts, action, value.reason, @intCast(self.schedule.capacity())),
        // A list is never asked about: the reviewer is told nothing.
        .list => try card.writeAll("{\"kind\":\"scheduled_tasks\",\"action\":\"list\"}"),
        .create => |value| {
            const model = try modelName(self, a, value.input.model_selection.?.target);
            const schedule = itemSchedule(if (value.input.recurrence) |recurrence| recurrence else .{ .calendar = .{
                .start_at_unix_seconds = value.first_run,
                .timezone = value.zone,
                .frequency = value.input.local_recurrence.?.frequency,
                .days = value.input.local_recurrence.?.days,
            } }, value.zone);
            try card.writeAll("{\"kind\":\"scheduled_tasks\",\"action\":\"create\",\"task\":{\"title\":");
            try writeText(card, &text, value.input.title);
            try card.writeAll(",\"instruction\":");
            try writeText(card, &text, tool.utf8Prefix(value.input.input, card_instruction_bytes));
            if (value.input.input.len > card_instruction_bytes) try card.writeAll(",\"instructionCut\":true");
            try card.writeAll(",\"schedule\":");
            try tool.writeSchedule(card, schedule);
            try card.print(",\"timezone\":\"{s}\",\"nextRun\":\"", .{@tagName(value.zone)});
            try tool.writeLocalTime(card, localTime(value.zone, value.first_run));
            try card.writeAll("\",\"model\":");
            try writeText(card, &text, model);
            try card.print(",\"approvalMode\":\"{s}\"}}}}", .{@tagName(value.input.approval_mode)});

            try facts.writeAll("Host facts for this request, from MetaWork's records: It creates scheduled task \"");
            try facts.writeAll(try projected(self, a, value.input.title));
            try facts.writeAll("\", ");
            try writeScheduleWords(facts, schedule, value.zone);
            try facts.writeAll(", first run ");
            try tool.writeLocalTime(facts, localTime(value.zone, value.first_run));
            try facts.print(", approval mode {s}, model {s}. The instruction is in the arguments.", .{ @tagName(value.input.approval_mode), model });
        },
        .content => |value| {
            const view = value.view;
            const zone = shownZone(self, view);
            const before_schedule = itemSchedule(view.recurrence, zone);
            try card.print("{{\"kind\":\"scheduled_tasks\",\"action\":\"update\",\"task\":", .{});
            try writeCardItem(self, a, card, &text, view);
            try card.writeAll(",\"after\":{");
            var wrote = false;
            if (value.changed.title) {
                try card.writeAll("\"title\":");
                try writeText(card, &text, value.input.title);
                wrote = true;
            }
            if (value.changed.instruction) {
                if (wrote) try card.writeByte(',');
                try card.writeAll("\"instruction\":");
                try writeText(card, &text, tool.utf8Prefix(value.input.input, card_instruction_bytes));
                if (value.input.input.len > card_instruction_bytes) try card.writeAll(",\"instructionCut\":true");
                wrote = true;
            }
            const after_schedule: ?tool.ItemSchedule = if (value.changed.schedule) itemSchedule(if (value.input.recurrence) |recurrence| recurrence else .{ .calendar = .{
                .start_at_unix_seconds = value.next_run.?,
                .timezone = value.zone.?,
                .frequency = value.input.local_recurrence.?.frequency,
                .days = value.input.local_recurrence.?.days,
            } }, value.zone.?) else null;
            if (after_schedule) |schedule| {
                if (wrote) try card.writeByte(',');
                try card.writeAll("\"schedule\":");
                try tool.writeSchedule(card, schedule);
                try card.print(",\"timezone\":\"{s}\",\"nextRun\":\"", .{@tagName(value.zone.?)});
                try tool.writeLocalTime(card, localTime(value.zone.?, value.next_run.?));
                try card.writeByte('"');
            }
            try card.writeAll("}}");

            try writeFactsTarget(self, a, facts, "It changes", view, before_schedule, zone);
            try facts.writeAll(":");
            var first = true;
            if (value.changed.title) {
                try facts.writeAll(" title from \"");
                try facts.writeAll(try projected(self, a, view.title));
                try facts.writeAll("\" to \"");
                try facts.writeAll(try projected(self, a, value.input.title));
                try facts.writeAll("\"");
                first = false;
            }
            if (after_schedule) |schedule| {
                try facts.writeAll(if (first) " schedule from " else "; schedule from ");
                try writeScheduleWords(facts, before_schedule, zone);
                try facts.writeAll(" to ");
                try writeScheduleWords(facts, schedule, value.zone.?);
                first = false;
            }
            if (value.changed.instruction) try facts.writeAll(if (first) " the instruction" else "; the instruction");
            try facts.writeAll(if (value.changed.instruction) ". An instruction change is in the arguments." else ".");
        },
        .pause => |value| {
            const view = value.view;
            const zone = shownZone(self, view);
            try card.print("{{\"kind\":\"scheduled_tasks\",\"action\":\"{s}\",\"task\":", .{if (value.paused) "pause" else "resume"});
            try writeCardItem(self, a, card, &text, view);
            try card.writeByte('}');
            try writeFactsTarget(self, a, facts, if (value.paused) "It pauses" else "It resumes", view, itemSchedule(view.recurrence, zone), zone);
            if (!value.paused) if (view.recurrence.firstAtOrAfter(self.schedule.now() orelse 0) catch null) |next| {
                try facts.writeAll(", next run ");
                try tool.writeLocalTime(facts, localTime(zone, next));
            };
            try facts.writeAll(".");
        },
        .delete => |view| {
            const zone = shownZone(self, view);
            try card.writeAll("{\"kind\":\"scheduled_tasks\",\"action\":\"delete\",\"task\":");
            try writeCardItem(self, a, card, &text, view);
            try card.writeByte('}');
            try writeFactsTarget(self, a, facts, "It deletes", view, itemSchedule(view.recurrence, zone), zone);
            try facts.writeAll(". Runs it already made are kept.");
        },
    }
}

fn writeText(writer: *std.Io.Writer, text: anytype, value: []const u8) PreviewError!void {
    text.writeJson(writer, value) catch return error.WriteFailed;
}

/// A plan as its card shows it before the call: the fields a person needs
/// to know which plan this is.
fn writeCardItem(self: *Runtime, a: std.mem.Allocator, card: *std.Io.Writer, text: anytype, view: ItemView) PreviewError!void {
    const zone = shownZone(self, view);
    try card.print("{{\"id\":\"{d}\",\"title\":", .{view.id});
    try writeText(card, text, view.title);
    try card.writeAll(",\"instruction\":");
    try writeText(card, text, tool.utf8Prefix(view.input, card_instruction_bytes));
    if (view.input.len > card_instruction_bytes) try card.writeAll(",\"instructionCut\":true");
    try card.writeAll(",\"schedule\":");
    try tool.writeSchedule(card, itemSchedule(view.recurrence, zone));
    try card.print(",\"timezone\":\"{s}\",\"nextRun\":", .{@tagName(zone)});
    if (view.next_run_at_unix_seconds) |next| {
        try card.writeByte('"');
        try tool.writeLocalTime(card, localTime(zone, next));
        try card.writeByte('"');
    } else try card.writeAll("null");
    try card.writeAll(",\"model\":");
    try writeText(card, text, try modelName(self, a, view.binding.model_ref));
    try card.print(",\"approvalMode\":\"{s}\"}}", .{@tagName(modeOf(view.permission_profile))});
}

fn writeFactsTarget(self: *Runtime, a: std.mem.Allocator, facts: *std.Io.Writer, verb: []const u8, view: ItemView, schedule: tool.ItemSchedule, zone: Zone) PreviewError!void {
    try facts.print("Host facts for this request, from MetaWork's records: {s} scheduled task #{d} \"", .{ verb, view.id });
    try facts.writeAll(try projected(self, a, view.title));
    try facts.writeAll("\" (");
    try writeScheduleWords(facts, schedule, zone);
    try facts.print(", approval mode {s})", .{@tagName(modeOf(view.permission_profile))});
}

fn writeProblem(card: *std.Io.Writer, facts: *std.Io.Writer, action: ?tool.Action, sentence: []const u8) PreviewError!void {
    try card.writeAll("{\"kind\":\"scheduled_tasks\",\"action\":");
    if (action) |value| try card.print("\"{s}\"", .{@tagName(value)}) else try card.writeAll("null");
    try card.writeAll(",\"refusal\":\"invalid\"}");
    try facts.print("Host facts for this request, from MetaWork's records: MetaWork will refuse it: {s}.", .{sentence});
}

fn writeRefusal(card: *std.Io.Writer, facts: *std.Io.Writer, action: tool.Action, reason: tool.Refusal, limit: u32) PreviewError!void {
    try card.print("{{\"kind\":\"scheduled_tasks\",\"action\":\"{s}\",\"refusal\":\"{s}\"}}", .{ @tagName(action), @tagName(reason) });
    try facts.writeAll("Host facts for this request, from MetaWork's records: MetaWork will refuse it: ");
    try reason.writeSentence(facts, limit);
    try facts.writeAll(".");
}

/// A schedule in words, as the reviewer reads it: `daily at 09:00
/// (Asia/Shanghai)`.
fn writeScheduleWords(writer: *std.Io.Writer, schedule: tool.ItemSchedule, zone: Zone) std.Io.Writer.Error!void {
    const minute = schedule.minute orelse 0;
    const names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
    switch (schedule.kind) {
        .daily => try writer.print("daily at {d:0>2}:{d:0>2}", .{ minute / 60, minute % 60 }),
        .hourly => try writer.print("hourly at minute {d}", .{minute % 60}),
        .weekly => {
            try writer.writeAll("weekly on ");
            var first = true;
            for (names, 0..) |day, index| if (schedule.weekdays & (@as(u32, 1) << @intCast(index)) != 0) {
                if (!first) try writer.writeAll(", ");
                first = false;
                try writer.writeAll(day);
            };
            try writer.print(" at {d:0>2}:{d:0>2}", .{ minute / 60, minute % 60 });
        },
        .monthly => {
            try writer.writeAll("monthly on days ");
            var first = true;
            for (0..31) |index| if (schedule.days & (@as(u32, 1) << @intCast(index)) != 0) {
                if (!first) try writer.writeAll(", ");
                first = false;
                try writer.print("{d}", .{index + 1});
            };
            try writer.print(" at {d:0>2}:{d:0>2}", .{ minute / 60, minute % 60 });
        },
        .once => {
            const date = schedule.date.?;
            try writer.print("once on {d:0>4}-{d:0>2}-{d:0>2} at {d:0>2}:{d:0>2}", .{ date.year, date.month, date.day, minute / 60, minute % 60 });
        },
        .yearly => {
            const date = schedule.date.?;
            try writer.print("yearly on {d:0>2}-{d:0>2} at {d:0>2}:{d:0>2}", .{ date.month, date.day, minute / 60, minute % 60 });
        },
        .interval => {
            const date = schedule.date.?;
            try writer.print("every {d} seconds from {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ schedule.every_seconds, date.year, date.month, date.day, minute / 60, minute % 60 });
        },
    }
    try writer.print(" ({s})", .{@tagName(zone)});
}
