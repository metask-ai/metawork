//! The memory evaluation's hold on Product Control (docs/plans/memory-v1.md
//! §10.2). The evaluation (tests/memory_eval.zig) runs on a worker thread
//! and asks through `driver()`; the thread that owns Product Control calls
//! `serve` on each pass and answers. It reads only what the Renderer reads
//! -- the Task snapshot, a Run's Tool pages, and Settings' memory listing --
//! and acts only as a person could: create and delete Tasks, send a
//! message, refuse an approval, Stop a Run, delete notes and switch memory.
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

    /// Every note there is, as Settings reads it, its text included.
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
        const task_view = self.readTask(scratch_state.allocator(), active.task) catch return;
        const run_view = findRun(task_view, active.run_id.?) orelse return;
        if (field(task_view, "pendingUi")) |pending| {
            const request_id = number(field(pending, "requestId")) orelse 0;
            if (request_id != 0 and request_id != active.answered_request and number(field(pending, "runId")) == active.run_id.?) {
                active.answered_request = request_id;
                if (control.respondUi(active.task, active.run_id.?, request_id, .{ .permission = .deny_once })) {
                    active.denied += 1;
                } else |failure| self.report.say("memory_approval_refusal_failed", @errorName(failure));
            }
        }
        if (field(run_view, "terminal") == null) {
            const tool_calls = number(field(field(run_view, "toolLog") orelse .null, "count")) orelse 0;
            const elapsed: u64 = @intCast(@max(0, now - active.started_ms));
            if (active.stopped == null) if (evaluation.stopFor(tool_calls, elapsed)) |reason| {
                active.stopped = reason;
                control.stopTask(active.task) catch |failure| self.report.say("memory_run_stop_failed", @errorName(failure));
            };
            return;
        }
        // Ended: read it again into the worker's arena, where the answer lives.
        const final_task = try self.readTask(active.arena, active.task);
        const final_run = findRun(final_task, active.run_id.?) orelse return error.RunMissing;
        const observation = try self.observe(active.arena, final_run, active.*, now);
        self.active = null;
        self.respond(.{ .run = observation });
    }

    /// The Task's page of the snapshot the Renderer reads.
    fn readTask(self: *Side, arena: std.mem.Allocator, task: u64) !std.json.Value {
        const control = self.control;
        var read = try control.writeSnapshot(self.view, .{ .task_id = task });
        while (read.bytes == 0) read = try control.continueSnapshot(read.id, self.view);
        var offset: usize = 0;
        while (offset < read.bytes) : (offset += product_control.projection_step_bytes)
            try control.writeSnapshotRange(read.id, self.view, offset, @min(product_control.projection_step_bytes, read.bytes - offset));
        const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, self.view[0..read.bytes], .{ .allocate = .alloc_always });
        const page = field(root, "taskPage") orelse return error.TaskMissing;
        return field(page, "task") orelse error.TaskMissing;
    }

    fn observe(self: *Side, arena: std.mem.Allocator, run_view: std.json.Value, active: Active, now: i64) !evaluation.RunObservation {
        const terminal = field(run_view, "terminal").?;
        const model_error = field(terminal, "modelError");
        const usage = field(run_view, "usage") orelse .null;
        const memory = field(run_view, "memory") orelse .null;
        var tools: std.ArrayList(evaluation.ToolCall) = .empty;
        var after: u64 = 0;
        while (true) {
            const page = try self.control.writeProcessPage(self.view, active.task, active.run_id.?, after, null);
            if (page.state != .ready) break;
            try appendTools(arena, &tools, page.json);
            after = page.next_after_order orelse break;
        }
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
            .tools = tools.items,
            .elapsed_ms = @intCast(@max(0, now - active.started_ms)),
            .approvals_denied = active.denied,
            .stopped = active.stopped,
        };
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

/// The Tool records of one process page, in order. The page interleaves
/// the Run's thinking blocks, which carry no Tool name: they are passed
/// over and never kept.
fn appendTools(arena: std.mem.Allocator, tools: *std.ArrayList(evaluation.ToolCall), page_json: []const u8) !void {
    const entries = try std.json.parseFromSliceLeaky(std.json.Value, arena, page_json, .{});
    if (entries != .array) return error.ProcessPageInvalid;
    for (entries.array.items) |entry| {
        const name = string(field(entry, "name")) orelse continue;
        const failed = field(entry, "isError");
        try tools.append(arena, .{
            .name = try arena.dupe(u8, name),
            .input = try arena.dupe(u8, string(field(entry, "input")) orelse ""),
            .is_error = if (failed) |value| value == .bool and value.bool else false,
        });
    }
}

fn findRun(task_view: std.json.Value, run_id: u64) ?std.json.Value {
    const runs = field(task_view, "runs") orelse return null;
    if (runs != .array) return null;
    for (runs.array.items) |entry| if (number(field(entry, "id")) == run_id) return entry;
    return null;
}

test "projection counts are read from numbers and decimal strings, and a refused model names its status" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const task = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"runs":[{"id":"7","terminal":{"outcome":"failed","cause":null,"modelError":{"category":"authentication","httpStatus":401}},"usage":{"input":"12","output":"3"},"memory":{"state":"applied","global":2,"project":1,"omitted":0},"toolLog":{"count":"4"},"output":{"response":"done"}}],"pendingUi":null}
    , .{});
    try std.testing.expect(findRun(task, 8) == null);
    const run = findRun(task, 7).?;
    try std.testing.expectEqual(@as(?u64, 4), number(field(field(run, "toolLog").?, "count")));
    try std.testing.expectEqual(@as(?u16, 401), httpStatus(field(field(run, "terminal").?, "modelError").?));
    try std.testing.expect(field(task, "pendingUi") == null);
    try std.testing.expect(field(field(run, "terminal").?, "cause") == null);
    try std.testing.expectEqualStrings("done", string(field(field(run, "output").?, "response")).?);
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
    try std.testing.expectError(error.ProcessPageInvalid, appendTools(arena, &tools, "{}"));
}
