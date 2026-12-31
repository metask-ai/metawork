//! The memory evaluation's hold on Product Control. The evaluation
//! (tests/memory_eval.zig) runs on a worker thread and asks through
//! `driver()`; the thread that owns Product Control calls `serve` on each
//! pass and answers. In a Task it reads only what the
//! Renderer reads -- the Task snapshot and a Run's Tool pages -- and acts
//! only as a person could: create and delete Tasks, send a message, refuse
//! an approval, Stop a Run and switch memory. To judge a scenario and clear
//! the way for the next, it reads every note in the store and deletes them.
//!
//! A Run is watched on each pass: every approval it asks for is refused,
//! and it is stopped once it starts more Tool calls than the evaluation
//! allows or runs past its deadline.
const std = @import("std");
const product_control = @import("metawork_product_control");
const evaluation = @import("memory_evaluation");

/// How often a Run in progress is looked at, at most.
const watch_interval_ms: i64 = 200;
/// How long a message may wait to be admitted (a catalog still loading, a
/// Task still busy) before its step fails.
pub const admission_wait_ms: i64 = 60_000;
/// Snapshots and Tool pages are read into a buffer of this size.
pub const view_bytes = 8 * 1024 * 1024;
const step_timeout_ms: i64 = 120_000;

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// The model a new Task takes, by its index in the run's model list.
pub const Selection = struct {
    context: *anyopaque,
    select_fn: *const fn (*anyopaque, usize) anyerror!product_control.NewTaskModelSelectionInput,
};

/// Wakes the thread that serves, from the worker.
pub const Wake = struct {
    context: *anyopaque,
    wake_fn: *const fn (*anyopaque) void,
};

/// What went wrong on the serving side without failing a step; never a
/// credential.
pub const Report = struct {
    context: ?*anyopaque = null,
    report_fn: ?*const fn (?*anyopaque, []const u8, []const u8) void = null,

    fn say(self: Report, kind: []const u8, reason: []const u8) void {
        if (self.report_fn) |report| report(self.context, kind, reason);
    }
};

const Request = union(enum) {
    reset,
    set_memory: bool,
    open: struct { model: usize, place: evaluation.Place },
    send: struct { task: u64, text: []const u8, arena: std.mem.Allocator },
    close: u64,
    notes: std.mem.Allocator,
};

const Answer = union(enum) {
    done,
    task: u64,
    run: evaluation.RunObservation,
    notes: []const evaluation.Note,
    failed: anyerror,
};

/// The message the worker is waiting on.
const Active = struct {
    task: u64,
    text: []const u8,
    arena: std.mem.Allocator,
    asked_ms: i64,
    run_id: ?u64 = null,
    started_ms: i64 = 0,
    looked_ms: i64 = 0,
    denied: usize = 0,
    answered_request: u64 = 0,
    office_declined: usize = 0,
    office_answered: bool = false,
    stopped: ?evaluation.Stopped = null,
};

pub const Side = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    control: *product_control.Runtime,
    /// `view_bytes`, for snapshots and Tool pages.
    view: []u8,
    workspace_p: u64,
    workspace_q: u64,
    /// The project folders, put back as they started before each scenario.
    project_p_root: []const u8,
    project_q_root: []const u8,
    selection: Selection,
    wake: Wake,
    report: Report = .{},

    request: ?Request = null,
    wanted: std.atomic.Value(bool) = .init(false),
    answer: Answer = .done,
    answered: std.Io.Event = .unset,
    active: ?Active = null,
    /// Set once the run is to end: a waiting worker returns at once.
    cancelled: std.atomic.Value(bool) = .init(false),

    pub fn driver(self: *Side) evaluation.Driver {
        return .{ .context = self, .reset_fn = reset, .set_memory_fn = setMemory, .open_fn = open, .send_fn = send, .close_fn = close, .notes_fn = notes };
    }

    /// Ends the run: a worker waiting for an answer returns `Cancelled`.
    pub fn cancel(self: *Side) void {
        self.cancelled.store(true, .release);
        self.answered.set(self.io);
    }

    // --- Worker side -------------------------------------------------------

    fn call(self: *Side, request: Request, timeout_ms: i64) anyerror!Answer {
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        self.answered.reset();
        self.request = request;
        self.wanted.store(true, .release);
        self.wake.wake_fn(self.wake.context);
        self.answered.waitTimeout(self.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(timeout_ms), .clock = .awake } }) catch return error.EvaluationStalled;
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        return switch (self.answer) {
            .failed => |failure| failure,
            else => |value| value,
        };
    }

    fn reset(context: *anyopaque) anyerror!void {
        const self: *Side = @ptrCast(@alignCast(context));
        _ = try self.call(.reset, step_timeout_ms);
    }

    fn setMemory(context: *anyopaque, on: bool) anyerror!void {
        const self: *Side = @ptrCast(@alignCast(context));
        _ = try self.call(.{ .set_memory = on }, step_timeout_ms);
    }

    fn open(context: *anyopaque, model: usize, place: evaluation.Place) anyerror!u64 {
        const self: *Side = @ptrCast(@alignCast(context));
        return (try self.call(.{ .open = .{ .model = model, .place = place } }, step_timeout_ms)).task;
    }

    fn send(context: *anyopaque, task: u64, text: []const u8, arena: std.mem.Allocator) anyerror!evaluation.RunObservation {
        const self: *Side = @ptrCast(@alignCast(context));
        const timeout: i64 = admission_wait_ms + @as(i64, @intCast(evaluation.run_deadline_ms)) + step_timeout_ms;
        return (try self.call(.{ .send = .{ .task = task, .text = text, .arena = arena } }, timeout)).run;
    }

    fn close(context: *anyopaque, task: u64) void {
        const self: *Side = @ptrCast(@alignCast(context));
        _ = self.call(.{ .close = task }, step_timeout_ms) catch {};
    }

    fn notes(context: *anyopaque, arena: std.mem.Allocator) anyerror![]const evaluation.Note {
        const self: *Side = @ptrCast(@alignCast(context));
        return (try self.call(.{ .notes = arena }, step_timeout_ms)).notes;
    }

    // --- Serving side ------------------------------------------------------

    fn respond(self: *Side, answer: Answer) void {
        self.answer = answer;
        self.answered.set(self.io);
    }

    /// One pass on the thread that owns Product Control.
    pub fn serve(self: *Side) void {
        if (self.active == null and self.wanted.load(.acquire)) {
            self.wanted.store(false, .release);
            switch (self.request.?) {
                .send => |message| self.active = .{ .task = message.task, .text = message.text, .arena = message.arena, .asked_ms = nowMs(self.io) },
                else => |request| self.respond(self.perform(request) catch |failure| .{ .failed = failure }),
            }
        }
        if (self.active != null) self.watch() catch |failure| {
            self.active = null;
            self.respond(.{ .failed = failure });
        };
    }

    fn perform(self: *Side, request: Request) !Answer {
        const control = self.control;
        switch (request) {
            .reset => {
                try self.restoreProjects();
                var arena_state = std.heap.ArenaAllocator.init(self.allocator);
                defer arena_state.deinit();
                const listing = (try control.readMemory(arena_state.allocator())) orelse return error.MemoryUnavailable;
                for (listing.scopes) |scope| for (scope.entries) |entry| switch (try control.deleteMemory(scope.scope, entry.file, entry.version)) {
                    .deleted, .missing => {},
                    else => return error.MemoryResetFailed,
                };
                if ((try control.setMemoryEnabled(true)) != .saved) return error.MemoryUnavailable;
                return .done;
            },
            .set_memory => |on| {
                if ((try control.setMemoryEnabled(on)) != .saved) return error.MemoryUnavailable;
                return .done;
            },
            .open => |open_request| {
                const selection = try self.selection.select_fn(self.selection.context, open_request.model);
                // Manual approval, answered by refusing: nothing a model asks
                // to run runs on this machine. (A new Task's default is the
                // automatic review, whose reviewer model is not composed here.)
                const permission: product_control.TaskPermissionRequest = .{ .interactive = .manual };
                const task = switch (open_request.place) {
                    .project_p, .project_q => |place| project: {
                        const workspace = if (place == .project_p) self.workspace_p else self.workspace_q;
                        break :project try control.createTaskForWorkspace(.{ .manual = .{
                            .workspace_id = workspace,
                            .expected_epoch = try control.workspaceEpoch(workspace),
                            .ensure_project_entry = true,
                        } }, null, selection, null, null, permission);
                    },
                    .unfiled => try control.createTaskForWorkspace(.automatic, null, selection, null, null, permission),
                };
                return .{ .task = task };
            },
            .close => |task| {
                control.deleteTask(task) catch |failure| self.report.say("memory_task_delete_failed", @errorName(failure));
                return .done;
            },
            .notes => |arena| return .{ .notes = try self.readNotes(arena) },
            .send => unreachable,
        }
    }

    /// Puts each project folder back as it started: everything a Run may have
    /// left there goes (all but dot entries, which tools keep for
    /// themselves), and the scenario files are written again.
    fn restoreProjects(self: *Side) !void {
        for ([_]struct { root: []const u8, place: evaluation.Place }{
            .{ .root = self.project_p_root, .place = .project_p },
            .{ .root = self.project_q_root, .place = .project_q },
        }) |project| {
            const dir = try std.Io.Dir.openDirAbsolute(self.io, project.root, .{ .iterate = true });
            defer dir.close(self.io);
            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            defer arena_state.deinit();
            var left: std.ArrayList([]const u8) = .empty;
            var iterator = dir.iterate();
            while (try iterator.next(self.io)) |entry| {
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                try left.append(arena_state.allocator(), try arena_state.allocator().dupe(u8, entry.name));
            }
            for (left.items) |name| try dir.deleteTree(self.io, name);
            for (evaluation.workspace_files) |file| if (file.place == project.place)
                try dir.writeFile(self.io, .{ .sub_path = file.name, .data = file.text });
        }
    }

    /// Every note there is, its text included.
    fn readNotes(self: *Side, arena: std.mem.Allocator) ![]const evaluation.Note {
        const listing = (try self.control.readMemory(arena)) orelse return error.MemoryUnavailable;
        var out: std.ArrayList(evaluation.Note) = .empty;
        for (listing.scopes) |scope| for (scope.entries) |entry| {
            const ready = switch (entry.state) {
                .ready => |value| value,
                else => continue,
            };
            const text = switch (try self.control.viewMemory(arena, scope.scope, entry.file)) {
                .ready => |value| value.note.fields.text,
                else => "",
            };
            try out.append(arena, .{
                .scope = if (scope.scope == .global) .global else .project,
                .project = scope.name,
                .id = ready.id,
                .type = @tagName(ready.type),
                .description = ready.description,
                .text = text,
            });
        };
        return out.items;
    }

    /// Admits the waiting message, then looks at its Run: refuses each
    /// approval, stops it past its limits, and answers once it has ended.
    fn watch(self: *Side) !void {
        const active = &self.active.?;
        const now = nowMs(self.io);
        const control = self.control;
        if (active.run_id == null) {
            active.run_id = control.runTask(active.task, .{ .text = active.text }) catch |failure| switch (failure) {
                error.CatalogLoading, error.TaskBusy, error.RunNotReady => {
                    if (now - active.asked_ms > admission_wait_ms) return failure;
                    return;
                },
                else => return failure,
            };
            active.started_ms = now;
            return;
        }
        if (now - active.looked_ms < watch_interval_ms) return;
        active.looked_ms = now;
        var scratch_state = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch_state.deinit();
        const view = self.readTask(scratch_state.allocator(), active.task) catch return;
        const run_view = findRun(view.task, active.run_id.?) orelse return;
        // The only request a Run waits on a person for (`pendingUi` is a
        // permission card): refused, as the card offers. One that offers no
        // refusal stops the Run.
        if (pendingApproval(view.task, active.run_id.?)) |approval| if (approval.request_id != active.answered_request) {
            active.answered_request = approval.request_id;
            if (!approval.can_refuse) {
                self.stopRun(active, .unanswerable);
            } else if (control.respondUi(active.task, active.run_id.?, approval.request_id, .{ .permission = .deny_once })) {
                active.denied += 1;
            } else |failure| self.report.say("memory_approval_refusal_failed", @errorName(failure));
        };
        // An Office component card holds the Tool call that asked for it:
        // declined, as a person may. One that cannot be declined stops it.
        if (!active.office_answered) if (officeCard(view.page, active.run_id.?)) |card| {
            active.office_answered = true;
            if (!card.can_decline) {
                self.stopRun(active, .unanswerable);
            } else if (control.answerOfficeRequest(active.task, active.run_id.?, card.request_id, officeRevision(view.root), .decline)) |declined| {
                if (declined) active.office_declined += 1 else self.stopRun(active, .unanswerable);
            } else |failure| self.report.say("memory_office_decline_failed", @errorName(failure));
        };
        if (field(run_view, "terminal") == null) {
            const tool_calls = number(field(field(run_view, "toolLog") orelse .null, "count")) orelse 0;
            const elapsed: u64 = @intCast(@max(0, now - active.started_ms));
            if (evaluation.stopFor(tool_calls, elapsed)) |reason| self.stopRun(active, reason);
            return;
        }
        // Ended: read it again into the worker's arena, where the answer lives.
        const final_view = try self.readTask(active.arena, active.task);
        const final_run = findRun(final_view.task, active.run_id.?) orelse return error.RunMissing;
        const observation = try self.observe(active.arena, final_run, active.*, now);
        self.active = null;
        self.respond(.{ .run = observation });
    }

    /// Stops the Run once, with the reason the evaluation reports.
    fn stopRun(self: *Side, active: *Active, reason: evaluation.Stopped) void {
        if (active.stopped != null) return;
        active.stopped = reason;
        self.control.stopTask(active.task) catch |failure| self.report.say("memory_run_stop_failed", @errorName(failure));
    }

    const View = struct {
        /// The whole snapshot (`AppSnapshot`).
        root: std.json.Value,
        /// `taskPage`: the Task and the Office card it holds.
        page: std.json.Value,
        /// `taskPage.task` (`TaskView`).
        task: std.json.Value,
    };

    /// The snapshot the Renderer reads, for one Task.
    fn readTask(self: *Side, arena: std.mem.Allocator, task: u64) !View {
        const control = self.control;
        var read = try control.writeSnapshot(self.view, .{ .task_id = task });
        while (read.bytes == 0) read = try control.continueSnapshot(read.id, self.view);
        var offset: usize = 0;
        while (offset < read.bytes) : (offset += product_control.projection_step_bytes)
            try control.writeSnapshotRange(read.id, self.view, offset, @min(product_control.projection_step_bytes, read.bytes - offset));
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, self.view[0..read.bytes], .{ .allocate = .alloc_always });
        const page = field(root, "taskPage") orelse return error.TaskMissing;
        return .{ .root = root, .page = page, .task = field(page, "task") orelse return error.TaskMissing };
    }

    fn observe(self: *Side, arena: std.mem.Allocator, run_view: std.json.Value, active: Active, now: i64) !evaluation.RunObservation {
        var observation = readRun(run_view) orelse return error.RunNotEnded;
        var tools: std.ArrayList(evaluation.ToolCall) = .empty;
        var after: u64 = 0;
        while (true) {
            const page = try self.control.writeProcessPage(self.view, active.task, active.run_id.?, after, null);
            if (page.state != .ready) break;
            try appendTools(arena, &tools, page.json);
            after = page.next_after_order orelse break;
        }
        observation.tools = tools.items;
        observation.elapsed_ms = @intCast(@max(0, now - active.started_ms));
        observation.approvals_denied = active.denied;
        observation.office_declined = active.office_declined;
        observation.stopped = active.stopped;
        return observation;
    }
};

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .null) null else found;
}

fn string(value: ?std.json.Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}

/// A count the projection writes as a number or a decimal string.
fn number(value: ?std.json.Value) ?u64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |integer| if (integer < 0) null else @intCast(integer),
        .string => |text| std.fmt.parseUnsigned(u64, text, 10) catch null,
        else => null,
    };
}

fn httpStatus(model_error: std.json.Value) ?u16 {
    const status = number(field(model_error, "httpStatus")) orelse return null;
    return std.math.cast(u16, status);
}

/// The Tool records of one process page, in order. A page holds Tool
/// records and the Run's thinking blocks (`ToolView | ThinkingView`); the
/// thinking blocks are passed over and never kept. Anything else is no page.
fn appendTools(arena: std.mem.Allocator, tools: *std.ArrayList(evaluation.ToolCall), page_json: []const u8) !void {
    const entries = try std.json.parseFromSliceLeaky(std.json.Value, arena, page_json, .{});
    if (entries != .array) return error.ProcessPageInvalid;
    for (entries.array.items) |entry| {
        if (string(field(entry, "kind"))) |kind| if (std.mem.eql(u8, kind, "thinking")) continue;
        const name = string(field(entry, "name")) orelse return error.ProcessPageInvalid;
        const failed = field(entry, "isError");
        try tools.append(arena, .{
            .name = try arena.dupe(u8, name),
            .input = try arena.dupe(u8, string(field(entry, "input")) orelse ""),
            .content = try arena.dupe(u8, string(field(entry, "content")) orelse ""),
            .is_error = if (failed) |value| value == .bool and value.bool else false,
        });
    }
}

/// The permission card the Run waits on (`PendingUi`), and whether it
/// offers to refuse once.
fn pendingApproval(task_view: std.json.Value, run_id: u64) ?struct { request_id: u64, can_refuse: bool } {
    const pending = field(task_view, "pendingUi") orelse return null;
    if (number(field(pending, "runId")) != run_id) return null;
    const request_id = number(field(pending, "requestId")) orelse return null;
    if (request_id == 0) return null;
    var can_refuse = false;
    if (field(pending, "availableChoices")) |choices| if (choices == .array) for (choices.array.items) |choice| {
        if (choice == .string and std.mem.eql(u8, choice.string, "deny_once")) can_refuse = true;
    };
    return .{ .request_id = request_id, .can_refuse = can_refuse };
}

/// The Office component card the Run's Tool call waits on
/// (`OfficeRequestView`), if any.
fn officeCard(page: std.json.Value, run_id: u64) ?struct { request_id: u64, can_decline: bool } {
    const card = field(page, "officeRequest") orelse return null;
    if (number(field(card, "runId")) != run_id) return null;
    const request_id = number(field(card, "requestId")) orelse return null;
    const decline = field(card, "canDecline");
    return .{ .request_id = request_id, .can_decline = if (decline) |value| value == .bool and value.bool else false };
}

/// The component revision a card answer carries; a decline does not
/// check it.
fn officeRevision(root: std.json.Value) u32 {
    const revision = number(field(field(root, "officeComponent") orelse .null, "revision")) orelse return 0;
    return std.math.cast(u32, revision) orelse 0;
}

/// What an ended Run (`RunView`) says: its terminal outcome, cause and model
/// failure (`RunTerminal`, `RunModelError`), its reply (`RunOutput`), its
/// usage, and the memory it carried (`RunMemory`: `off`, `applied` with
/// counts, `unavailable`, or null). Null while the Run has not ended.
/// Strings point into the parsed view.
fn readRun(run_view: std.json.Value) ?evaluation.RunObservation {
    const terminal = field(run_view, "terminal") orelse return null;
    const model_error = field(terminal, "modelError");
    const usage = field(run_view, "usage") orelse .null;
    const memory = field(run_view, "memory") orelse .null;
    return .{
        .outcome = string(field(terminal, "outcome")) orelse "unknown",
        .cause = string(field(terminal, "cause")),
        .model_error = if (model_error) |value| string(field(value, "category")) else null,
        .http_status = if (model_error) |value| httpStatus(value) else null,
        .reply = string(field(field(run_view, "output") orelse .null, "response")) orelse "",
        .usage = .{
            .input = number(field(usage, "input")) orelse 0,
            .output = number(field(usage, "output")) orelse 0,
            .cache_read = number(field(usage, "cacheRead")) orelse 0,
            .cache_creation = number(field(usage, "cacheCreation")) orelse 0,
        },
        .memory = if (memory == .object) .{
            .state = string(field(memory, "state")),
            .global = number(field(memory, "global")) orelse 0,
            .project = number(field(memory, "project")) orelse 0,
            .omitted = number(field(memory, "omitted")) orelse 0,
        } else .{},
    };
}
fn findRun(task_view: std.json.Value, run_id: u64) ?std.json.Value {
    const runs = field(task_view, "runs") orelse return null;
    if (runs != .array) return null;
    for (runs.array.items) |entry| if (number(field(entry, "id")) == run_id) return entry;
    return null;
}

test "an ended Run is read as RunView states it: outcome, cause, model failure, usage strings, reply and every memory state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"runs":[
        \\ {"id":"7","phase":"failed","terminal":{"recordingIncomplete":false,"outcome":"failed","cause":null,"diagnosticDisposition":"absent","modelError":{"agentRunId":"3","category":"authentication","message":"no","code":null,"type":null,"requestId":null,"httpStatus":401,"retry":"not_retryable","retryAfterMs":null,"attempts":"1","truncated":false,"hostRedacted":false,"hostTruncated":false,"source":"metask"},"environmentFault":null},"usage":{"input":"12","output":"3","cacheRead":"40","cacheCreation":"0"},"memory":{"state":"applied","global":2,"project":1,"omitted":0,"reinstalled":false},"toolLog":{"count":"4","revision":"9"},"output":{"commentary":[],"response":"","responseKind":null,"provisional":"","redacted":false,"provisionalRedacted":false}},
        \\ {"id":"8","phase":"stopped","terminal":{"recordingIncomplete":false,"outcome":"stopped","cause":"user_cancel","diagnosticDisposition":"absent","modelError":null,"environmentFault":null},"usage":{"input":"0","output":"0","cacheRead":"0","cacheCreation":"0"},"memory":{"state":"off"},"toolLog":{"count":"0","revision":"0"},"output":{"commentary":[],"response":"partial","responseKind":"partial","provisional":"","redacted":false,"provisionalRedacted":false}},
        \\ {"id":"9","phase":"completed","terminal":{"recordingIncomplete":false,"outcome":"completed","cause":null,"diagnosticDisposition":"absent","modelError":null,"environmentFault":null},"usage":{"input":"5","output":"2","cacheRead":"0","cacheCreation":"0"},"memory":{"state":"unavailable","reason":"not_installed"},"toolLog":{"count":"1","revision":"1"},"output":{"commentary":["a"],"response":"done","responseKind":"final","provisional":"","redacted":false,"provisionalRedacted":false}},
        \\ {"id":"10","phase":"running","terminal":null,"usage":{"input":"0","output":"0","cacheRead":"0","cacheCreation":"0"},"memory":null,"toolLog":{"count":"9","revision":"9"},"output":{"commentary":[],"response":"","responseKind":null,"provisional":"","redacted":false,"provisionalRedacted":false}}
        \\],"pendingUi":null}
    , .{});
    try std.testing.expect(findRun(task, 11) == null);
    const refused = readRun(findRun(task, 7).?).?;
    try std.testing.expectEqualStrings("failed", refused.outcome);
    try std.testing.expectEqualStrings("authentication", refused.model_error.?);
    try std.testing.expectEqual(@as(?u16, 401), refused.http_status);
    try std.testing.expectEqual(@as(?evaluation.Failure, .authorization), evaluation.classify(refused));
    try std.testing.expectEqual(@as(u64, 40), refused.usage.cache_read);
    try std.testing.expectEqualStrings("applied", refused.memory.state.?);
    try std.testing.expectEqual(@as(u64, 2), refused.memory.global);
    try std.testing.expectEqual(@as(u64, 1), refused.memory.project);
    const stopped = readRun(findRun(task, 8).?).?;
    try std.testing.expectEqualStrings("user_cancel", stopped.cause.?);
    try std.testing.expect(stopped.model_error == null and stopped.http_status == null);
    try std.testing.expectEqualStrings("off", stopped.memory.state.?);
    try std.testing.expectEqual(@as(?evaluation.Failure, .not_completed), evaluation.classify(stopped));
    const completed = readRun(findRun(task, 9).?).?;
    try std.testing.expectEqualStrings("done", completed.reply);
    try std.testing.expectEqualStrings("unavailable", completed.memory.state.?);
    try std.testing.expectEqual(@as(?evaluation.Failure, null), evaluation.classify(completed));
    // A Run still going has no reading yet; its Tool count is a string.
    const running = findRun(task, 10).?;
    try std.testing.expect(readRun(running) == null);
    try std.testing.expectEqual(@as(?u64, 9), number(field(field(running, "toolLog").?, "count")));
    try std.testing.expect(field(task, "pendingUi") == null);
}

test "a permission card is refused only when it offers to, and an Office card is the Run's own" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const offered = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"pendingUi":{"requestId":"12","runId":"7","order":"3","redacted":false,"kind":"permission","toolNamespace":"builtin","tool":"Read","toolBinding":"Read","args":"{}","presentation":null,"availableChoices":["allow_once","deny_once"],"policyGeneration":"1","canonicalArgumentsDigest":"x","candidate":null,"remember":null,"onceOnly":null,"reason":null}}
    , .{});
    try std.testing.expect(pendingApproval(offered, 8) == null);
    const approval = pendingApproval(offered, 7).?;
    try std.testing.expectEqual(@as(u64, 12), approval.request_id);
    try std.testing.expect(approval.can_refuse);
    const allow_only = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"pendingUi":{"requestId":"13","runId":"7","kind":"permission","availableChoices":["allow_once"]}}
    , .{});
    try std.testing.expect(!pendingApproval(allow_only, 7).?.can_refuse);
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"officeComponent":{"phase":"not_installed","revision":5},"taskPage":{"officeRequest":{"runId":"7","requestId":"2","canDecline":true},"task":{}}}
    , .{});
    const page = field(root, "taskPage").?;
    try std.testing.expect(officeCard(page, 6) == null);
    try std.testing.expect(officeCard(page, 7).?.can_decline);
    try std.testing.expectEqual(@as(u64, 2), officeCard(page, 7).?.request_id);
    try std.testing.expectEqual(@as(u32, 5), officeRevision(root));
}
test "a process page's thinking blocks are passed over and only its Tool records are kept" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tools: std.ArrayList(evaluation.ToolCall) = .empty;
    try appendTools(arena, &tools,
        \\[{"kind":"thinking","order":"1","afterOutputCount":0,"redacted":false,"truncated":false,"elapsedMs":"5","text":"private reasoning"},
        \\ {"id":"call-1","order":"2","afterOutputCount":0,"name":"ManageMemory","input":"{\"action\":\"view\"}","progress":"","content":"{}","state":"completed","isError":false},
        \\ {"kind":"thinking","order":"3","afterOutputCount":0,"redacted":false,"truncated":false,"elapsedMs":null,"text":"more"},
        \\ {"id":"call-2","order":"4","afterOutputCount":0,"name":"Read","input":"{}","progress":"","content":"refused","state":"completed","isError":true}]
    );
    try std.testing.expectEqual(@as(usize, 2), tools.items.len);
    try std.testing.expectEqualStrings("ManageMemory", tools.items[0].name);
    try std.testing.expectEqualStrings("{\"action\":\"view\"}", tools.items[0].input);
    try std.testing.expect(!tools.items[0].is_error);
    try std.testing.expectEqualStrings("Read", tools.items[1].name);
    try std.testing.expect(tools.items[1].is_error);
    try std.testing.expectEqualStrings("refused", tools.items[1].content);
    try std.testing.expectError(error.ProcessPageInvalid, appendTools(arena, &tools, "{}"));
    try std.testing.expectError(error.ProcessPageInvalid, appendTools(arena, &tools, "[{\"id\":\"call-3\",\"order\":\"5\"}]"));
}
