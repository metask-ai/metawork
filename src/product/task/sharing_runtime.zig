//! What Task does for its shared conversation: the facts an opening is
//! planned from, the one call on the Session under way, and taking over what
//! was written elsewhere. `sharing` decides; Control carries out its actions
//! (`shared_tasks.zig`) through these.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const task_policy = @import("product_task_policy");
const input_queue = @import("input_queue.zig");
const goal = @import("goal.zig");
const recovery_job = @import("product_task_recovery_job");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const find = runtime.findTask;
const sharing = task_state.sharing;
const machine = sharing.machine;
const adoption = sharing.adoption;
const sharing_job = task_state.sharing_job;

/// What is due for a Task's shared conversation.
pub const Due = union(enum) {
    none,
    /// Tell `sharing`.
    event: sharing.Event,
    /// Have the history take the id of the session that is to be made: nothing
    /// is made under it before.
    record_id,
    /// Start the restore that opens it.
    open,
    /// Write the adoption that is already applied.
    commit,
    /// Have the history take that the Task leaves its shared copy.
    leave,
};

/// How long an opening waits for a title MetaWork is writing into the same
/// conversation. That takes milliseconds; nothing else ends the wait while
/// AgentCore is there and its disk does not answer.
pub const title_wait_ms: i64 = 5_000;

/// The next thing due, taken. Main thread.
pub fn takeDue(self: *Runtime, task_id: u64, now_ms: i64) Due {
    const task = find(self, task_id) orelse return .none;
    if (task.durable.shared.bindingConst() == null) return .none;
    if (task.sharing_answer) |answer| {
        task.sharing_answer = null;
        return .{ .event = .{ .open_answered = answer } };
    }
    if (task.sharing_job) |job| if (job.done.load(.acquire)) {
        task.sharing_job = null;
        const work = job.work;
        switch (job.finish()) {
            .confirmed => |confirmed| {
                if (confirmed.writer) |writer| task.sharing_last_writer = writer;
                return .{ .event = .{ .confirm_answered = confirmed.answer } };
            },
            .turns => |value| {
                var turns = value orelse return .{ .event = .{ .adopted = false } };
                defer turns.deinit(self.allocator);
                takeOver(self, task, work.turns.way, &turns) catch return .{ .event = .{ .adopted = false } };
                task.sharing_commit_pending = true;
            },
        }
    };
    if (task.sharing_commit_pending) return .commit;
    if (task.leaves_large_copy) return .leave;
    if (task.sharing_open_at_ms) |at| if (now_ms >= at and !waitsForTitle(task, now_ms - at)) {
        if (task.shared_id_unrecorded) return .record_id;
        task.sharing_open_at_ms = null;
        // A restore would only refuse it, without saying why.
        if (task_policy.sharedWay(task) == .checkpoint and !checkpointUsable(task))
            return .{ .event = .{ .open_answered = .checkpoint_unusable } };
        return .open;
    };
    if (task.sharing == .writer and task.sharing.writer == .syncing and now_ms >= task.sharing.writer.syncing.deadline_ms)
        return .{ .event = .tick };
    const letting_go = task.runtime.let_go != null or (task.sharing == .writer and task.sharing.writer == .yielding);
    if (task.sharing == .writer and !letting_go) task.sharing_open_wanted = false;
    if (waitingMessage(task)) |message| switch (task.sharing) {
        .closed => return .{ .event = .{ .open = message } },
        // Until the first look is back the message opens it: nothing is known
        // to be new, and what is there is read under the lock.
        .viewer => |viewer| if (viewer.opening == null) return .{ .event = .{ .open = message } },
        .writer => {},
    };
    if (task.sharing_open_wanted and (task.sharing == .closed or (task.sharing == .viewer and task.sharing.viewer.opening == null))) {
        task.sharing_open_wanted = false;
        return .{ .event = .{ .open = null } };
    }
    return .none;
}

/// While AgentCore writes MetaWork's own title into the conversation it says that
/// somebody has it, and the message would come back for nobody's sake. An
/// archive or a deletion is no reason to wait: no message is for those.
fn waitsForTitle(task: *const task_state.Task, waited_ms: i64) bool {
    const asking = task.shared_progress.asking orelse return false;
    return asking.change == .rename and waited_ms < title_wait_ms;
}

fn waitingMessage(task: *const task_state.Task) ?machine.MessageId {
    for (task.input_submissions.items) |*record| if (record.state == .waiting)
        return std.hash.Wyhash.hash(0, record.submission.operationId());
    return null;
}

/// The folders the history knows were there: some Task has something saved in
/// each. As they were spelled then; whether one is the folder in use, the disk
/// says (`agent.saved_change.sameDirectory`).
pub fn foldersUsed(self: *const Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
    var folders: std.ArrayList([]const u8) = .empty;
    each: for (self.tasks) |entry| if (entry) |task| {
        const saved = task.durable.shared.bindingConst() orelse continue;
        if (!saved.published) continue;
        for (folders.items) |known| if (agent.saved_change.spelledAlike(known, saved.root)) continue :each;
        try folders.append(arena, try arena.dupe(u8, saved.root));
    };
    return folders.toOwnedSlice(arena);
}

/// What a restore's worker tells from whether the folder may still be made.
/// Null when it may not whatever the disk says: something was said in the Task.
pub fn folderHistory(self: *const Runtime, task: *const task_state.Task, io: ?std.Io) std.mem.Allocator.Error!?recovery_job.FolderHistory {
    const binding = task.durable.shared.bindingConst() orelse return null;
    const looks_with = io orelse return null;
    if (task_policy.anythingSaid(task)) return null;
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena.deinit();
    const root = try arena.allocator().dupe(u8, binding.root);
    const used = try foldersUsed(self, arena.allocator());
    return .{ .io = looks_with, .root = root, .used = used, .arena = arena.state };
}

/// How the conversation is opened, from what is stored and the last look.
pub fn planOpening(self: *const Runtime, task_id: u64, from_copy: bool) sharing.opening.Plan {
    const task = runtime.findTaskConst(self, task_id) orelse return .not_shared;
    const binding = task.durable.shared.bindingConst() orelse return .not_shared;
    if (task.sharing != .viewer) return .not_shared;
    const viewer = &task.sharing.viewer;
    return sharing.opening.plan(.{
        .binding = binding,
        .has_checkpoint = task.durable.checkpoint != null,
        .all_saved = allSaved(task),
        .from_copy = from_copy,
        .unbound = if (binding.own) |own| if (agent.SyncConfirmation.ContentId.from(own.content_id)) |id| (id.savedBytes() orelse 0) >= agent.large_copy_bytes else false else false,
        .begun = task_policy.anythingSaid(task),
        .observation = machine.observationOf(viewer, binding.published),
        .shown = viewer.shown,
    });
}

/// Every Run that ended is known to be in the shared copy, but for what an
/// edited message there replaced, what AgentCore took nothing of in, and what it
/// never had.
pub fn allSaved(task: *const task_state.Task) bool {
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        if (run.refusedInput() == null and run.shared_copy != .saved and !task_policy.replacedInCopy(task, run) and !leftNoTrace(task, run)) return false;
    };
    return true;
}

/// Whether AgentCore never had the Run, and the conversation is as it was. An
/// edit had taken turns out of it by then: a checkpoint may still have those.
fn leftNoTrace(task: *const task_state.Task, run: *const task_state.RunRecord) bool {
    if (run.core_handoff.load(.acquire) != .not_handed) return false;
    for (task.durable.runs) |*entry| if (entry.*) |*other| if (other.superseded_by_run_id == run.id) return false;
    return true;
}

pub const checkpointUsable = task_policy.sharedCheckpointUsable;

pub fn openAt(self: *Runtime, task_id: u64, at_ms: i64) void {
    const task = find(self, task_id) orelse return;
    task.sharing_open_at_ms = at_ms;
}

pub const StartError = error{ UnknownTask, SessionClosing, RuntimeShuttingDown, Busy, OutOfMemory, ThreadUnavailable };

/// Asks AgentCore who wrote the conversation last, and whether what is on
/// screen is what is on disk.
pub fn startConfirm(self: *Runtime, task_id: u64, shown: sharing.ContentId, agent_runtime: agent.RuntimePort) StartError!void {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const binding = task.durable.shared.bindingConst() orelse return error.UnknownTask;
    const workspace = try self.allocator.dupe(u8, task.durable.workspace_root);
    errdefer self.allocator.free(workspace);
    return start(self, task_id, .{ .confirm = .{ .shown = shown, .session_id = binding.session_id, .workspace = workspace } }, agent_runtime);
}

/// Reads where the turns begin that `takeOver` sorts. `confirmed` is the
/// version AgentCore has just found on disk.
pub fn startAdoption(self: *Runtime, task_id: u64, way: sharing.opening.Way, confirmed: sharing.ContentId, agent_runtime: agent.RuntimePort) StartError!void {
    const task = find(self, task_id) orelse return error.UnknownTask;
    const binding = task.durable.shared.bindingConst() orelse return error.UnknownTask;
    return start(self, task_id, .{ .turns = .{
        .session_id = binding.session_id,
        .from = if (binding.own) |own| own.count else 0,
        .tail_digest = if (binding.own) |own| own.tail_digest else null,
        .version = if (binding.own) |own| sharing.ContentId.of(own.content_id) else null,
        .last_turn = lastTurn(task),
        .way = way,
        .confirmed = confirmed,
    } }, agent_runtime);
}

fn start(self: *Runtime, task_id: u64, work: sharing_job.Work, agent_runtime: agent.RuntimePort) StartError!void {
    const task = find(self, task_id) orelse return error.UnknownTask;
    if (task.sharing_job != null) return error.Busy;
    var access = task.runtime.acquireAccess() catch |err| return switch (err) {
        error.RuntimeShuttingDown => error.RuntimeShuttingDown,
        else => error.SessionClosing,
    };
    errdefer access.deinit();
    var lease = task.runtime.worker_leases.acquire() catch return error.Busy;
    errdefer lease.deinit();
    const job = try self.allocator.create(sharing_job.Job);
    errdefer self.allocator.destroy(job);
    job.* = .{
        .allocator = self.allocator,
        .agent_runtime = agent_runtime,
        .access = access,
        .lease = lease.take(),
        .work = work,
    };
    job.thread = std.Thread.spawn(.{}, sharing_job.Job.run, .{job}) catch {
        lease = job.lease.take();
        return error.ThreadUnavailable;
    };
    task.sharing_job = job;
}

fn ownRuns(
    allocator: std.mem.Allocator,
    task: *const task_state.Task,
    way: sharing.opening.Way,
    edit: ?*const task_state.RunRecord,
) std.mem.Allocator.Error![]adoption.OwnRun {
    var runs: std.ArrayList(adoption.OwnRun) = .empty;
    errdefer runs.deinit(allocator);
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        // One still waiting to be sent has no place yet.
        const terminal = task_state.terminalPayload(run) orelse continue;
        // Nor has one that AgentCore did not take in, ever.
        if (run.refusedInput() != null) continue;
        // Nor has one that was edited away. The checkpoint has the edit from
        // when it was taken, the shared copy from when that was written.
        if (if (way == .transcript) task_policy.replacedInCopy(task, run) else task_policy.runSuperseded(task, run)) continue;
        if (edit) |by| if (run.superseded_by_run_id == by.id) continue;
        try runs.append(allocator, .{
            .id = run.id,
            .at = if (run.conversation_position) |position| position -| 1 else null,
            .input = inputDigest(run),
            .retries = run.input == .retry,
            .finished = terminal.phase != .interrupted,
            .unbegun = run.core_handoff.load(.acquire) == .not_handed,
            .covered = run.coverage == .covered,
            .copy = run.shared_copy,
            .added = try addedDigests(allocator, run),
        });
    };
    std.mem.sort(adoption.OwnRun, runs.items, {}, struct {
        fn earlier(_: void, left: adoption.OwnRun, right: adoption.OwnRun) bool {
            return left.id < right.id;
        }
    }.earlier);
    return runs.toOwnedSlice(allocator);
}

pub const ReadPlacement = struct {
    /// Where what is not MetaWork's own begins; equal to `count` when
    /// everything read belongs to MetaWork's saved Runs.
    begins: u64,
    /// The Run it follows; null before the first one.
    after_run: ?u64,
};

fn hasUnsavedRun(task: *const task_state.Task) bool {
    for (task.durable.runs) |*entry| if (entry.*) |*run| if (run.shared_copy == .unsaved) return true;
    return false;
}

/// Where what a viewer read belongs, by the same rules as `takeOver`
/// (`adoption.adopt`). Returns null when the reading cannot be placed without
/// guessing, so the caller shows what it read as-is.
pub fn placeRead(
    allocator: std.mem.Allocator,
    task: *const task_state.Task,
    content_id: []const u8,
    count: u64,
    first: u64,
    before_digest: ?[32]u8,
    turns: []const adoption.Turn,
) std.mem.Allocator.Error!?ReadPlacement {
    const binding = task.durable.shared.bindingConst() orelse return null;
    const unconfirmed = task.shared_unconfirmed orelse task.shared_tail;
    // Already confirmed conversations need no main-thread placement pass.
    if (binding.own != null and unconfirmed == null) return null;

    const exact_own = if (unconfirmed) |*saved| exact: {
        if (!std.mem.eql(u8, &binding.session_id, &saved.session_id)) break :exact false;
        if (!std.mem.eql(u8, saved.content_id.slice(), content_id) or saved.count != count) break :exact false;
        if (hasUnsavedRun(task)) break :exact false;
        if (binding.own) |own| {
            const before = if (saved.before) |*known| known else break :exact false;
            if (own.count != before.count or !std.meta.eql(own.tail_digest, before.tail_digest)) break :exact false;
            if (!std.mem.eql(u8, own.content_id, saved.content_id.slice()) and !std.mem.eql(u8, own.content_id, before.content_id.slice())) break :exact false;
        } else if (saved.before != null) break :exact false;
        break :exact true;
    } else false;

    const own_count = if (binding.own) |own| own.count else 0;
    if (first > own_count) return null;

    const tail: adoption.Tail = if (binding.own) |own| tail: {
        if (exact_own) break :tail .same;
        if (std.mem.eql(u8, own.content_id, content_id)) break :tail .same;
        const expected = own.tail_digest orelse break :tail .unknown;
        const found = before_digest orelse return null;
        if (!std.mem.eql(u8, &expected, &found)) return null;
        break :tail .same;
    } else .same;

    if (tail == .unknown and own_count > 0 and first > 0) return null;

    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const runs = try ownRuns(arena.allocator(), task, .transcript, null);
    if (!exact_own) {
        if (binding.own) |own| if (count == own.count and (first > 0 or !adoption.turnsKept(runs, turns, own.count))) return null;
    }
    var result = try adoption.adopt(allocator, .{
        .way = .transcript,
        .runs = runs,
        .own_count = own_count,
        .own_tail = tail,
        .count = count,
        .turns = turns,
        // Only trust `.metawork` when this exact `content_id` is the version
        // MetaWork itself wrote. Otherwise treat the last writer as someone
        // else so a regenerated answer is never hidden.
        .last_writer = if (exact_own) .metawork else .other,
        .placed_after = if (task.durable.foreign_segments.getLastOrNull()) |last| last.after_run_id orelse 0 else 0,
        .placed_to = if (task.durable.foreign_segments.getLastOrNull()) |last| last.last_message +| 1 else 0,
    });
    defer result.deinit(allocator);
    if (result.drop_segments) return null;
    if (result.segments.len == 0) return .{ .begins = count, .after_run = null };
    return .{
        .begins = result.segments[0].first_message,
        .after_run = result.segments[0].after_run_id,
    };
}

/// Sorts the conversation into what is MetaWork's own and what is not, and
/// records it. Applied as a whole or not at all: `Unstorable` when the history
/// could not keep it. The history is written for every Task at once, so what one
/// of them could not keep would hold back all the others.
pub fn takeOver(self: *Runtime, task: *task_state.Task, way: sharing.opening.Way, turns: *const agent.SavedTurns) (std.mem.Allocator.Error || error{Unstorable})!void {
    const allocator = self.allocator;
    const binding = task.durable.shared.binding() orelse return;
    const edit = if (way == .transcript) editWrittenLater(task, binding, turns) else null;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const runs = try ownRuns(arena.allocator(), task, way, edit);
    const seen = try allocator.alloc(adoption.Turn, turns.turns.len);
    defer allocator.free(seen);
    for (seen, turns.turns) |*target, turn| target.* = .{ .at = turn.at, .input = turn.input };
    const own_count = if (edit) |by| by.conversation_position.? - 1 else if (binding.own) |own| own.count else 0;
    // The version MetaWork named last, and nothing else.
    const unchanged = if (binding.own) |own| std.mem.eql(u8, own.content_id, turns.content_id.slice()) else false;
    var result = try adoption.adopt(allocator, .{
        .way = way,
        .runs = runs,
        .own_count = own_count,
        .own_tail = tail: {
            if (edit != null) break :tail .unknown;
            const own = binding.own orelse break :tail .same;
            // Nothing is another than it was, also where its last message was
            // never read.
            if (unchanged) break :tail .same;
            const expected = own.tail_digest orelse break :tail .unknown;
            const found = turns.before_digest orelse {
                // All of it was read. It is as long as it was and ends as it
                // did, so its turns say whether it changed before that or was
                // only written anew, as a compaction does.
                const ends_alike = turns.count == own.count and std.meta.eql(turns.last_digest, own.tail_digest);
                break :tail if (ends_alike and adoption.turnsKept(runs, seen, own.count)) .same else .changed;
            };
            break :tail if (std.mem.eql(u8, &expected, &found)) .same else .changed;
        },
        .count = turns.count,
        .turns = seen,
        // What is there behind what was confirmed is then MetaWork's too: its
        // last message was not read in time. Others may have opened it since.
        .last_writer = if (unchanged) .metawork else task.sharing_last_writer,
        .placed_after = if (task.durable.foreign_segments.getLastOrNull()) |last| last.after_run_id orelse 0 else 0,
        .placed_to = if (task.durable.foreign_segments.getLastOrNull()) |last| last.last_message +| 1 else 0,
    });
    defer result.deinit(allocator);
    const kept = if (result.drop_segments) 0 else task.durable.foreign_segments.items.len;
    if (kept + result.segments.len > task_state.shared_session.max_segments) return error.Unstorable;
    var before = if (kept == 0) null else task.durable.foreign_segments.getLast();
    for (result.segments) |segment| {
        if (!segment.valid(before)) return error.Unstorable;
        before = segment;
    }
    try task.durable.foreign_segments.ensureUnusedCapacity(allocator, result.segments.len);
    // What fails has failed; from here on everything is taken.
    task.shared_tail = null;
    task.shared_unconfirmed = null;
    task.shared_tail_unread_ms = null;
    task.shared_boundary_before = null;
    if (turns.count != 0 or way != .fresh)
        try binding.setOwn(allocator, turns.content_id.slice(), result.own_count, turns.last_digest);
    if (result.drop_segments) task.durable.foreign_segments.clearRetainingCapacity();
    task.durable.foreign_segments.appendSliceAssumeCapacity(result.segments);
    // Others went on from here, or back: the user looks at that first.
    if (result.drop_segments or for (result.segments) |segment| {
        if (segment.kind != .interrupted_run) break true;
    } else false) _ = goal.stop(self, task, .paused);
    for (result.marks) |mark| if (task_state.findRun(task.durable.runs, mark.run)) |run| {
        run.shared_copy = mark.copy;
        run.noteProjectionChange();
        if (mark.copy == .saved) task_policy.retireReplaced(task, run);
    };
    if (edit) |by| task_policy.retireReplaced(task, by);
    if (way != .fresh) binding.published = true;
}

/// What was typed reads the same in both places, pictures or not. The text of a
/// file or a Skill is not in the history, nor is how messages that quote
/// something were worded together.
fn inputDigest(run: *const task_state.RunRecord) ?[32]u8 {
    return switch (run.input) {
        .text => |text| if (text.redacted or text.quotes.len != 0) null else agent.saved_session.textInputDigest(text.value),
        .multimodal => |media| if (media.redacted or media.quotes.len != 0 or media.skill != null or hasFile(media.attachments)) null else agent.saved_session.textInputDigest(media.text orelse ""),
        // AgentCore writes a goal's round itself: that one is known by its place.
        .retry, .goal, .skill => null,
    };
}

/// What was added to a Run while it went, in the order AgentCore took it in,
/// each as `inputDigest`. Nothing where one may not have been taken in: the
/// user may have said the same again elsewhere, and that is not this Run's.
fn addedDigests(arena: std.mem.Allocator, run: *const task_state.RunRecord) std.mem.Allocator.Error![]const ?[32]u8 {
    const taken = task_policy.adoptedInputs(run) catch return &.{};
    const digests = try arena.alloc(?[32]u8, taken.items().len);
    for (digests, taken.items()) |*digest, record|
        digest.* = if (record.redacted or record.quotes.len != 0) null else agent.saved_session.textInputDigest(record.text);
    return digests;
}

/// MetaWork's own last turn in what it confirmed last. Null when that cannot be
/// compared, and then only the last message says whether anything changed: what
/// a file, a Skill or a quote was made of is not in the history, a masked
/// credential is another text there, and AgentCore may put a text in the place
/// of a picture. Null too when others wrote after it.
pub fn lastTurn(task: *const task_state.Task) ?sharing.facts.LastTurn {
    const binding = task.durable.shared.bindingConst() orelse return null;
    const own = binding.own orelse return null;
    var last: ?*const task_state.RunRecord = null;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        const at = (run.conversation_position orelse continue) -| 1;
        if (at >= own.count or run.shared_copy != .saved or run.input == .retry or run.refusedInput() != null or task_policy.replacedInCopy(task, run)) continue;
        if (last) |other| if (other.conversation_position.? > at) continue;
        last = run;
    };
    const run = last orelse return null;
    const at = run.conversation_position.? - 1;
    if (task.durable.foreign_segments.getLastOrNull()) |segment| if (at <= segment.last_message) return null;
    if (run.input == .multimodal and run.input.multimodal.attachments.len != 0) return null;
    return .{ .at = at, .input = inputDigest(run) orelse return null };
}

/// How many messages the shared copy has at least while every turn is there that
/// MetaWork saved in it, counted or not. A turn that was sent again has no place
/// of its own, and of one that was interrupted nothing may be there.
pub fn leastCount(task: *const task_state.Task) u64 {
    var least: u64 = 0;
    for (task.durable.runs) |*entry| if (entry.*) |*run| {
        const position = run.conversation_position orelse continue;
        if (position <= least or run.shared_copy != .saved or run.input == .retry) continue;
        const terminal = task_state.terminalPayload(run) orelse continue;
        if (terminal.phase == .interrupted or run.refusedInput() != null or task_policy.replacedInCopy(task, run)) continue;
        least = position;
    };
    return least;
}

/// The edit whose rewind AgentCore could not write at first, and wrote as the
/// Session closed: the history never heard of that. The copy ends where the
/// edited message was to be, or goes on with it.
fn editWrittenLater(task: *const task_state.Task, binding: *const task_state.shared_session.Binding, turns: *const agent.SavedTurns) ?*const task_state.RunRecord {
    const own = binding.own orelse return null;
    if (turns.count >= own.count) if (own.tail_digest) |expected| if (turns.before_digest) |found|
        if (std.mem.eql(u8, &expected, &found)) return null;
    var latest: u64 = 0;
    for (task.durable.runs) |*entry| if (entry.*) |*run| if (!task_policy.replacedInCopy(task, run)) {
        latest = @max(latest, run.superseded_by_run_id orelse 0);
    };
    const edit = task_state.findRunConst(task.durable.runs, latest) orelse return null;
    const at = (edit.conversation_position orelse return null) -| 1;
    if (at >= own.count) return null;
    // No edit goes back past what others wrote: that one came to nothing long
    // ago, and somebody else went back now.
    if (task.durable.foreign_segments.getLastOrNull()) |last| if (at <= last.last_message) return null;
    if (turns.count == at) return edit;
    const input = inputDigest(edit) orelse return null;
    for (turns.turns) |turn| if (turn.at == at) return if (std.mem.eql(u8, &(turn.input orelse return null), &input)) edit else null;
    return null;
}

fn hasFile(attachments: []const task_state.AttachmentRecord) bool {
    for (attachments) |attachment| if (attachment.kind == .file) return true;
    return false;
}

/// The adoption is in the history, or will never be.
pub fn finishCommit(self: *Runtime, task_id: u64) void {
    if (find(self, task_id)) |task| task.sharing_commit_pending = false;
}

/// Gives the waiting messages back: every one, because those behind the first
/// were written before what is there now as well. Their text stays with them.
pub fn returnMessages(self: *Runtime, task_id: u64, to: @FieldType(machine.ReturnedMessage, "to")) void {
    const task = find(self, task_id) orelse return;
    if (to == .draft) task.shared_message_returned = true;
    for (0..task.input_submissions.items.len) |index| input_queue.failWaitingInput(self, task_id, index, .{ .reason = switch (to) {
        .draft => .conversation_moved_on,
        .resend => .shared_conversation_unavailable,
    } });
}

/// The user is told that the conversation goes on from the shared copy.
pub fn noteFromCopy(self: *Runtime, task_id: u64) void {
    if (find(self, task_id)) |task| task.sharing_from_copy = true;
}
