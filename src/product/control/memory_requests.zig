//! Product Control's part in memory for Runs (docs/product-architecture.md,
//! 记忆存储): the `host:memory` section a Run starts with, assembled from the
//! Memory store's notes and the Agent contract's fixed text; the box Runs'
//! ManageMemory callbacks put calls in, which never waits for the main
//! thread; and the main thread's answers, made through the store.
//!
//! Memory owns the notes and every rule about them; the Agent contract owns
//! the tool's text. Control fixes a Run's project scope when the Run is
//! prepared and translates between the two vocabularies.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const agent = @import("metawork_agent_contract");
pub const tool = agent.manage_memory;
const memory = @import("metawork_product_memory");
const product_task = @import("metawork_product_task");

const format = memory.format;
const MemoryRun = product_task.Runtime.MemoryRun;
const MemoryProject = product_task.MemoryProject;
const MemoryPreparation = product_task.MemoryPreparation;

/// Calls waiting for the main thread. A Session has at most one waiting
/// call, so a full box means that many Sessions are calling at once.
pub const capacity = 16;
/// The most index lines of one scope a section carries; older notes are
/// left out and counted.
pub const max_scope_index_bytes = 8 * 1024;
/// How much of a project's name the section's heading shows.
const max_project_name_bytes = 256;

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

    pub fn input(self: *Mailbox, io: std.Io) agent.ManageMemoryInput {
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
    const calls = self.memory_requests.take(self.io, &buffer);
    if (calls.len == 0) return;
    var unavailable: [256]u8 = undefined;
    const result = self.allocator.alloc(u8, tool.max_result_bytes) catch null;
    defer if (result) |bytes| self.allocator.free(bytes);
    for (calls) |*call| {
        defer call.arguments.deinit();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const outcome = respond(self, arena.allocator(), call) catch refused(.unavailable);
        var writer = std.Io.Writer.fixed(result orelse &unavailable);
        write(&writer, outcome) catch {
            writer = std.Io.Writer.fixed(&unavailable);
            tool.writeResult(&writer, refused(.unavailable)) catch unreachable;
        };
        self.task_runtime.answerMemory(call.task_id, call.run_id, call.request_id, outcome.succeeded(), writer.buffered());
    }
}

/// A list that does not fit ends early, newest notes first; its count
/// still says how many there are.
fn write(writer: *std.Io.Writer, outcome: tool.Outcome) std.Io.Writer.Error!void {
    if (outcome != .listed) return tool.writeResult(writer, outcome);
    var listed = outcome.listed;
    while (true) : (listed.notes = listed.notes[0 .. listed.notes.len - 1]) {
        writer.end = 0;
        if (tool.writeResult(writer, .{ .listed = listed })) |_| return else |err| if (listed.notes.len == 0) return err;
    }
}

fn refused(reason: tool.Refusal) tool.Outcome {
    return .{ .refused = reason };
}

fn respond(self: *Runtime, a: std.mem.Allocator, call: *const Call) std.mem.Allocator.Error!tool.Outcome {
    // The capability goes only to Runs that carry memory; a call from any
    // other Run is refused here again.
    const run = self.task_runtime.memoryRun(call.task_id, call.run_id) orelse return refused(.not_available);
    if (run.stopping) return refused(.cancelled);
    var problem: tool.Problem = .malformed;
    var parsed = tool.parse(a, call.arguments.bytes, &problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .invalid = problem },
    };
    defer parsed.deinit();
    return perform(self, a, run, parsed.value);
}

/// Carries out one call for a Run that carries memory. Its strings point
/// into `a`.
pub fn perform(self: *Runtime, a: std.mem.Allocator, run: MemoryRun, request: tool.Request) std.mem.Allocator.Error!tool.Outcome {
    const store = if (self.memory_store) |*value| value else return refused(.unavailable);
    if (!store.available()) return refused(.unavailable);
    // Turned off while the Run goes on: nothing more is read or written.
    if (!store.enabled) return refused(.not_available);
    const scope: memory.Scope, const project: ?Project = switch (request.scope) {
        .global => .{ .global, null },
        .project => blk: {
            const value = projectOf(self, run.project orelse return refused(.no_project)) orelse return refused(.no_project);
            break :blk .{ .{ .project = value.key }, value };
        },
    };
    const project_name: ?[]const u8 = if (project) |value| value.name else null;
    switch (request.call) {
        .list => {
            const notes = try store.cleanEntries(a, scope);
            const listed = try a.alloc(tool.Listed, notes.len);
            for (notes, listed) |entry, *slot| slot.* = try listedOf(a, entry.note, entry.version);
            return .{ .listed = .{ .scope = request.scope, .notes = listed, .count = notes.len, .limit = format.max_notes_per_scope } };
        },
        .view => |id| {
            const file = fileOf(a, id) catch |err| return idRefusal(err);
            return switch (try store.view(a, scope, file)) {
                .ready => |ready| .{ .viewed = .{ .scope = request.scope, .note = try listedOf(a, ready.note, ready.version), .text = ready.note.fields.text } },
                .missing => refused(.not_found),
                .contains_credential, .unreadable => refused(.unreadable),
                .unavailable => refused(.unavailable),
            };
        },
        .save => |value| {
            const target: memory.store.Target = if (project) |known|
                .{ .project = .{ .key = known.key, .root = known.root, .name = known.name } }
            else
                .global;
            const fields = fieldsOf(value.note);
            return switch (try store.save(target, value.id, fields, self.memoryNow())) {
                .saved => |version| .{ .written = .{
                    .action = .saved,
                    .scope = request.scope,
                    .project = project_name,
                    .id = value.id,
                    .version = try versionText(a, version),
                    .note = contentOf(fields),
                } },
                .invalid_id => |defect| refused(if (defect == .reserved) .reserved_id else .invalid_id),
                .invalid_fields => |defect| refused(fieldRefusal(defect)),
                .contains_credential => refused(.contains_credential),
                .scope_full => refused(.scope_full),
                .exists => refused(.exists),
                .unavailable => refused(.unavailable),
                .failed => refused(.write_failed),
                .outcome_unknown => refused(.outcome_unknown),
            };
        },
        .update => |value| {
            const file = fileOf(a, value.id) catch |err| return idRefusal(err);
            // A version that does not parse names no note's state.
            const expected = format.Version.parse(value.version) orelse return refused(.changed);
            const previous: ?tool.Content = switch (try store.view(a, scope, file)) {
                .ready => |ready| contentOf(ready.note.fields),
                else => null,
            };
            const fields = fieldsOf(value.note);
            return switch (try store.update(scope, file, expected, fields, self.memoryNow())) {
                .saved => |version| .{ .written = .{
                    .action = .updated,
                    .scope = request.scope,
                    .project = project_name,
                    .id = value.id,
                    .version = try versionText(a, version),
                    .note = contentOf(fields),
                    .previous = previous,
                } },
                .missing => refused(.not_found),
                .conflict => refused(.changed),
                .not_editable => refused(.unreadable),
                .invalid_fields => |defect| refused(fieldRefusal(defect)),
                .contains_credential => refused(.contains_credential),
                .unavailable => refused(.unavailable),
                .failed => refused(.write_failed),
                .outcome_unknown => refused(.outcome_unknown),
            };
        },
        .delete => |value| {
            const file = fileOf(a, value.id) catch |err| return idRefusal(err);
            const expected = format.Version.parse(value.version) orelse return refused(.changed);
            // What the card shows the user was removed; a file whose
            // content may not be shown is deleted without it.
            const removed: ?tool.Content = switch (try store.view(a, scope, file)) {
                .ready => |ready| contentOf(ready.note.fields),
                else => null,
            };
            return switch (try store.delete(scope, file, expected)) {
                .deleted => .{ .written = .{
                    .action = .deleted,
                    .scope = request.scope,
                    .project = project_name,
                    .id = value.id,
                    .version = null,
                    .note = removed,
                } },
                .missing => refused(.not_found),
                .conflict => refused(.changed),
                .unavailable => refused(.unavailable),
                .failed => refused(.write_failed),
                .outcome_unknown => refused(.outcome_unknown),
            };
        },
    }
}

const Project = struct {
    key: format.ProjectKey,
    root: []const u8,
    name: []const u8,
};

/// The Run's project as its Workspace stands now, while it is the same
/// directory the Run was prepared with.
fn projectOf(self: *Runtime, scope: MemoryProject) ?Project {
    const facts = self.workspace.facts(scope.workspace_id) orelse return null;
    if (facts.kind != .manual) return null;
    const key = format.ProjectKey.of(facts.canonical_root);
    if (!std.mem.eql(u8, &key.bytes, &scope.key)) return null;
    return .{ .key = key, .root = facts.canonical_root, .name = facts.display_name };
}

const IdError = error{ Reserved, Invalid };

fn fileOf(a: std.mem.Allocator, id: []const u8) (IdError || std.mem.Allocator.Error)![]const u8 {
    if (format.validateId(id)) |defect| return if (defect == .reserved) error.Reserved else error.Invalid;
    var storage: [format.max_id_bytes + format.note_suffix.len]u8 = undefined;
    return a.dupe(u8, format.fileName(id, &storage));
}

fn idRefusal(err: (IdError || std.mem.Allocator.Error)) std.mem.Allocator.Error!tool.Outcome {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Reserved => refused(.reserved_id),
        error.Invalid => refused(.invalid_id),
    };
}

fn fieldRefusal(defect: format.FieldDefect) tool.Refusal {
    return switch (defect) {
        .description_empty => .description_empty,
        .description_too_long => .description_too_long,
        .description_not_one_line => .description_not_one_line,
        .text_empty => .text_empty,
        .text_too_long => .text_too_long,
        .invalid_utf8 => .invalid_text,
    };
}

fn fieldsOf(note: tool.Note) format.Fields {
    return .{ .type = typeOf(note.type), .description = note.description, .text = note.text };
}

fn contentOf(fields: format.Fields) tool.Content {
    return .{ .type = toolType(fields.type), .description = fields.description, .text = fields.text };
}

fn typeOf(value: tool.Type) format.Type {
    return switch (value) {
        .user => .user,
        .feedback => .feedback,
        .project => .project,
        .reference => .reference,
    };
}

fn toolType(value: format.Type) tool.Type {
    return switch (value) {
        .user => .user,
        .feedback => .feedback,
        .project => .project,
        .reference => .reference,
    };
}

fn versionText(a: std.mem.Allocator, version: format.Version) std.mem.Allocator.Error![]const u8 {
    const text = version.text();
    return a.dupe(u8, &text);
}

fn listedOf(a: std.mem.Allocator, note: format.Note, version: format.Version) std.mem.Allocator.Error!tool.Listed {
    const updated = note.updated.text();
    return .{
        .id = note.id,
        .type = toolType(note.fields.type),
        .description = note.fields.description,
        // The date alone: when a note changed matters to the day.
        .updated_at = try a.dupe(u8, updated[0..10]),
        .version = try versionText(a, version),
    };
}

/// A Run's memory, owned in the Run's slot until the Run is prepared.
pub const OwnedPreparation = struct {
    allocator: std.mem.Allocator,
    section: ?[]u8 = null,
    value: MemoryPreparation = .off,

    pub fn deinit(self: *OwnedPreparation) void {
        if (self.section) |text| self.allocator.free(text);
        self.* = undefined;
    }
};

/// What memory a Task's next Run is to carry: off, unavailable, or the
/// whole section with the project scope the Run's calls will mean. The
/// section lists each scope's notes newest first, up to its budget.
pub fn prepare(self: *Runtime, task_id: u64) std.mem.Allocator.Error!OwnedPreparation {
    var prepared: OwnedPreparation = .{ .allocator = self.allocator };
    const store = if (self.memory_store) |*value| value else return prepared;
    if (!store.available()) {
        prepared.value = .unavailable;
        return prepared;
    }
    if (!store.enabled) return prepared;
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var project: ?struct { scope: MemoryProject, key: format.ProjectKey, name: []const u8 } = null;
    if (self.task_runtime.taskProjectId(task_id) catch null) |workspace_id| {
        if (self.workspace.facts(workspace_id)) |facts| if (facts.kind == .manual) {
            const key = format.ProjectKey.of(facts.canonical_root);
            project = .{ .scope = .{ .workspace_id = workspace_id, .key = key.bytes }, .key = key, .name = facts.display_name };
        };
    }

    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();
    const writer = &out.writer;
    const section = tool.section;
    var omitted: usize = 0;
    var listed_global: usize = 0;
    var listed_project: usize = 0;
    writeAll(writer, &.{ section.heading, "\n\n", section.policy, "\n", if (project != null) section.with_project else section.without_project, "\n", section.closing, "\n\n", section.global_heading, "\n" }) catch return error.OutOfMemory;
    listed_global = writeScope(writer, try store.cleanEntries(a, .global), &omitted) catch return error.OutOfMemory;
    if (project) |value| {
        writeAll(writer, &.{ "\n", section.project_heading }) catch return error.OutOfMemory;
        writeName(writer, value.name) catch return error.OutOfMemory;
        writer.writeByte('\n') catch return error.OutOfMemory;
        listed_project = writeScope(writer, try store.cleanEntries(a, .{ .project = value.key }), &omitted) catch return error.OutOfMemory;
    }
    const text = try out.toOwnedSlice();
    var key: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &key, .{});
    prepared.section = text;
    prepared.value = .{ .ready = .{
        .section = text,
        .key = key,
        .global = @intCast(listed_global),
        .project = @intCast(listed_project),
        .omitted = @intCast(omitted),
        .project_scope = if (project) |value| value.scope else null,
    } };
    return prepared;
}

fn writeAll(writer: *std.Io.Writer, parts: []const []const u8) std.Io.Writer.Error!void {
    for (parts) |part| try writer.writeAll(part);
}

/// One scope's index lines, newest first, within its budget. A description
/// with a control character is left out: it could not be one line of the
/// section. Returns how many lines it wrote.
fn writeScope(writer: *std.Io.Writer, notes: []const memory.Store.CleanNote, omitted: *usize) std.Io.Writer.Error!usize {
    var used: usize = 0;
    var listed: usize = 0;
    for (notes) |entry| {
        const note = entry.note;
        if (hasControl(note.fields.description)) continue;
        var counter: std.Io.Writer.Discarding = .init(&.{});
        tool.section.writeLine(&counter.writer, note.id, toolType(note.fields.type), note.fields.description) catch unreachable;
        const bytes: usize = @intCast(counter.fullCount() + 1);
        if (used + bytes > max_scope_index_bytes) break;
        try tool.section.writeLine(writer, note.id, toolType(note.fields.type), note.fields.description);
        try writer.writeByte('\n');
        used += bytes;
        listed += 1;
    }
    if (listed == 0 and notes.len == 0) {
        try writer.writeAll(tool.section.none_yet);
        try writer.writeByte('\n');
    }
    const left_out = notes.len - listed;
    omitted.* += left_out;
    if (left_out != 0) {
        try tool.section.writeOmitted(writer, left_out);
        try writer.writeByte('\n');
    }
    return listed;
}

fn hasControl(text: []const u8) bool {
    for (text) |byte| if (byte < 0x20 or byte == 0x7f) return true;
    return false;
}

/// A project's name for the heading: one line, cut at a character
/// boundary.
fn writeName(writer: *std.Io.Writer, name: []const u8) std.Io.Writer.Error!void {
    var end: usize = @min(name.len, max_project_name_bytes);
    while (end < name.len and end > 0 and (name[end] & 0xc0) == 0x80) end -= 1;
    for (name[0..end]) |byte| try writer.writeByte(if (byte < 0x20 or byte == 0x7f) ' ' else byte);
}
