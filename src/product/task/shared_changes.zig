//! Renaming, archiving and deleting what a Task shares with other products
//! (docs/product-architecture.md, "共享会话"). `sharing.manage` decides; here
//! the Task keeps what is under way, says what AgentCore is asked next, and
//! takes the answer.
//!
//! AgentCore is asked on a thread of Product Control's. The job owns what it
//! needs and names no Task; its answer is taken on the main thread, and only
//! while it is still the one waited for.
//!
//! What may be interrupted, and what the next start then does:
//! - a deletion, by its mark in the history: it goes on;
//! - a title, by differing from the one both sides agreed on: it is written;
//! - an archive mark the shared copy has and the Task has not: it is taken;
//! - one only the Task has, as its Workspace was gone: it is written, once.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const task_state = @import("product_task_state");
const checkpoint_store = @import("product_task_checkpoint_store");
const task_deletion = @import("product_task_deletion");
const task_policy = @import("product_task_policy");
const sharing = @import("product_task_sharing");
const shared_session = task_state.shared_session;
const sharing_runtime = @import("sharing_runtime.zig");
const runtime_module = @import("runtime.zig");
const Runtime = runtime_module.Runtime;
const find = runtime_module.findTask;
const Task = task_state.Task;

const manage = sharing.manage;
const saved_change = agent.saved_change;
const ContentId = sharing.ContentId;

/// How long after AgentCore found a Session busy, which was idle to the Task, it is
/// asked again to write the title there. Whoever has a shared conversation open
/// looks once a second, so no timer is needed for it.
pub const busy_retry_ms: i64 = 10_000;

/// One change for AgentCore. Transferable: it names a Task by its number.
pub const Prepared = struct {
    arena: std.heap.ArenaAllocator.State,
    allocator: std.mem.Allocator,
    task_id: u64,
    serial: u64,
    published: bool,
    target: saved_change.Target,
    change: saved_change.Change,

    pub fn deinit(self: *Prepared) void {
        self.arena.promote(self.allocator).deinit();
        self.* = undefined;
    }
};

/// What an answer changed.
pub const Settled = struct {
    /// Something the history keeps.
    durable: bool = false,
    /// The deletion can take its next step.
    deletion: bool = false,
    /// The title that was there and was left: it goes before the Task's
    /// (`takeTitle`).
    titled: ?saved_change.Title = null,
};

// Asking for a change.

/// Whether a deletion may begin or go on. A Task that shares nothing always
/// may.
pub fn mayDelete(task: *Task) bool {
    const binding = task.durable.shared.bindingConst() orelse return true;
    if (binding.deleting) return true;
    // One change at a time; and the answer to it may be that somebody has it.
    if (task.shared_progress.asking == null and manage.allowed(task.sharing, .delete, clock(task))) return true;
    task.shared_progress.refused = .{ .change = .delete, .why = whyNow(task) };
    return false;
}

/// The last look counts as fresh here: AgentCore judges again with the lock.
fn clock(task: *const Task) i64 {
    return switch (task.sharing) {
        .viewer => |viewer| viewer.observed_at_ms orelse 0,
        .closed, .writer => 0,
    };
}

fn whyNow(task: *const Task) manage.Why {
    return switch (task.sharing) {
        .closed, .writer => .busy,
        .viewer => |viewer| switch (viewer.remote) {
            // Until somebody has looked, it may have been MetaWork itself.
            .held => if (viewer.observed_at_ms == null) .busy else .in_use,
            // It is being opened, or changed already.
            .unobserved => .busy,
            .handing_over => .handing_over,
            .deleted => .deleted,
            .root => |problem| manage.whyRoot(problem),
            .newer_format => .newer_format,
            .too_large => .failed,
            .free => .busy,
        },
    };
}

pub fn noteDeletionRequested(task: *Task) void {
    const progress = &task.shared_progress;
    progress.refused = null;
    progress.archive = null;
    // The user asks again about a copy nothing could be said of.
    if (progress.deletion == .held) progress.deletion = .marked;
}

pub fn deletionFacts(task: *const Task) task_deletion.Shared {
    if (task.durable.shared.bindingConst() == null) return .none;
    return switch (task.shared_progress.deletion) {
        .unmarked => .unmarked,
        .marked, .held => .there,
        .gone => .gone,
    };
}

pub const ArchiveRequest = enum {
    /// The Task shares nothing: its own mark is changed as ever.
    not_shared,
    /// It is changed once the shared copy has it.
    asked,
    refused,
};

/// Asks for the shared copy to be archived or brought back. The caller has
/// checked what blocks the Task itself.
pub fn requestArchive(task: *Task, archived: bool) ArchiveRequest {
    if (task.durable.shared.bindingConst() == null) return .not_shared;
    const progress = &task.shared_progress;
    const asked = if (progress.asking) |asking| asking.change == .archive and !asking.by_itself else false;
    if (asked or !manage.allowed(task.sharing, .archive, clock(task))) {
        progress.refused = .{ .change = .archive, .why = whyNow(task) };
        return .refused;
    }
    progress.refused = null;
    progress.archive = archived;
    return .asked;
}

/// Asks again about a shared copy nothing could be said of. True when there
/// was something to ask.
pub fn retry(task: *Task) bool {
    const progress = &task.shared_progress;
    if (progress.deletion != .held) return false;
    progress.deletion = .marked;
    progress.refused = null;
    return true;
}

/// How far MetaWork has come with its own changes of a shared copy. While
/// AgentCore makes one it has the session's lock, and what a look finds then
/// may be MetaWork itself, or what was there before.
pub const OwnChanges = struct {
    /// Tells one from the next; 0 before the first.
    last: u64,
    going: bool,

    pub fn of(task: *const Task) OwnChanges {
        return .{ .last = task.shared_progress.asked, .going = task.shared_progress.asking != null };
    }

    /// Whether one was going on at any time from `self` until `now`.
    pub fn anyUntil(self: OwnChanges, now: OwnChanges) bool {
        return self.going or now.going or self.last != now.last;
    }
};

// Asking AgentCore.

/// The next change AgentCore is to be asked for, at most one for each Task at
/// a time. Null when there is none, or no memory for it now.
pub fn prepareNext(self: *Runtime, now_ms: i64) ?Prepared {
    for (self.tasks) |entry| {
        const task = entry orelse continue;
        const binding = task.durable.shared.bindingConst() orelse continue;
        if (task.shared_progress.asking != null or task.read_only_history != null or task.leaves_large_copy) continue;
        const change = nextChange(task, now_ms) orelse continue;
        const prepared = prepare(self, task, binding, change) catch return null;
        task.shared_progress.asking = .{ .serial = prepared.serial, .change = switch (change) {
            .rename => .rename,
            .set_archived => .archive,
            .delete => .delete,
        }, .when = .of(task.sharing) };
        task.shared_progress.asked = prepared.serial;
        return prepared;
    }
    return prepareLateArchive(self);
}

/// An archive mark only the Task had when MetaWork last ended: its Workspace was
/// gone then. AgentCore is asked once after the start, for one Task at a time and
/// behind everything somebody waits for. Off screen only: a Task on screen is
/// looked at, and that has it written (`follow`). Whatever the shared copy has by
/// now, the mark is what it lacks: of two marks only one can be another.
fn prepareLateArchive(self: *Runtime) ?Prepared {
    for (self.tasks) |entry| if (entry) |task| if (task.shared_progress.asking != null) return null;
    for (self.tasks) |entry| {
        const task = entry orelse continue;
        const progress = &task.shared_progress;
        if (!progress.archive_unasked) continue;
        const binding = task.durable.shared.bindingConst() orelse continue;
        const synced = binding.synced orelse continue;
        if (synced.archived == task.durable.archived) {
            progress.archive_unasked = false;
            continue;
        }
        if (!binding.published or binding.deleting or task.deletion != .idle or task.read_only_history != null or
            progress.archive != null or task.sharing != .closed or task.runtime.hasAttachedSession() or task.runtime.hasClosingSession()) continue;
        const prepared = prepare(self, task, binding, .{ .set_archived = task.durable.archived }) catch return null;
        progress.archive_unasked = false;
        progress.asking = .{ .serial = prepared.serial, .change = .archive, .by_itself = true };
        progress.asked = prepared.serial;
        return prepared;
    }
    return null;
}

fn nextChange(task: *Task, now_ms: i64) ?saved_change.Change {
    const progress = &task.shared_progress;
    const binding = task.durable.shared.bindingConst().?;
    if (task.deletion == .deleting) {
        if (progress.deletion != .marked) return null;
        std.debug.assert(binding.deleting);
        const expected = manage.expectedContent(binding, if (progress.resumed) null else seen(task));
        return .{ .delete = saved_change.Version.of(expected.slice()).? };
    }
    if (binding.deleting) return null;
    if (progress.archive) |archived| {
        // Its Session is let go of first (`let_go.archive`), unless the Task
        // went to work again instead.
        if (task.runtime.hasAttachedSession() or task.runtime.hasClosingSession()) {
            if (task.sharing != .writer or task.sharing.writer != .yielding) {
                progress.archive = null;
                progress.refused = .{ .change = .archive, .why = .busy };
            }
            return null;
        }
        return .{ .set_archived = archived };
    }
    const title = renameDue(task, now_ms) orelse return null;
    return .{ .rename = .{ .title = title, .yields_to = yieldsTo(task) } };
}

/// The title MetaWork still owes the shared copy of a Task whose Session it
/// has, now that it quits and no work goes on there any more. One nobody gave
/// waits for the next start, which looks first.
pub fn prepareLastTitle(self: *Runtime, task_id: u64) ?Prepared {
    const task = find(self, task_id) orelse return null;
    const binding = task.durable.shared.bindingConst() orelse return null;
    const writer = if (task.sharing == .writer) task.sharing.writer else return null;
    if (writer != .idle and writer != .busy) return null;
    if (binding.deleting or task.shared_progress.asking != null or task.read_only_history != null) return null;
    if (giver(task) == .nobody) return null;
    // As in `renameDue`. A reading that does not come back would hold up
    // letting go of every conversation: the title waits for the next start.
    if (task.shared_tail_reading) return null;
    const title = titleOwed(task) orelse return null;
    const prepared = prepare(self, task, binding, .{ .rename = .{ .title = title, .yields_to = yieldsTo(task) } }) catch return null;
    task.shared_progress.asking = .{ .serial = prepared.serial, .change = .rename, .when = .of(task.sharing) };
    task.shared_progress.asked = prepared.serial;
    return prepared;
}

/// The version the user has seen, whatever wrote it.
fn seen(task: *const Task) ?ContentId {
    if (task.shared_progress.found) |found| return found;
    return switch (task.sharing) {
        .viewer => |viewer| viewer.shown,
        .closed, .writer => null,
    };
}

/// The title the shared copy lacks, when it can be written now.
fn renameDue(task: *const Task, now_ms: i64) ?[]const u8 {
    const title = titleOwed(task) orelse return null;
    // AgentCore has the file's lock while it reads, and writing a title waits
    // for that with the Session taken: the user's next message would wait too.
    if (task.shared_tail_reading) return null;
    // One given elsewhere goes before it: a look says so first.
    if (task.durable.shared.bindingConst().?.synced == null and task.shared_progress.title_unseen and giver(task) == .nobody) return null;
    // One that is still being thought of is written once.
    for (task.durable.runs) |*slot| if (slot.*) |*run| if (run.execution) |execution|
        switch (execution.automatic_title.state.load(.acquire)) {
            .pending, .running => return null,
            else => {},
        };
    const free = switch (task.sharing) {
        .closed => true,
        .viewer => |viewer| viewer.remote == .free and viewer.opening == null and !viewer.format_refused,
        .writer => |writer| writer == .idle,
    };
    if (!free) return null;
    if (task.shared_progress.rename_tried) |tried|
        if (tried.title == std.hash.Wyhash.hash(0, title) and std.meta.eql(tried.when, manage.When.of(task.sharing))) {
            const again_ms = tried.again_ms orelse return null;
            if (now_ms < again_ms) return null;
            // Nothing the user waits for is to wait for this.
            if (runtime_module.hasWaitingInputs(task) or task.runtime.let_go != null or task.deletion != .idle) return null;
        };
    return title;
}

/// The Task's title, unless both sides already agree on it or there is no
/// shared copy yet.
fn titleOwed(task: *const Task) ?[]const u8 {
    const binding = task.durable.shared.bindingConst().?;
    if (!binding.published) return null;
    const title = manage.sharedTitle(task.durable.title);
    if (binding.synced) |synced| if (std.mem.eql(u8, synced.title, title)) return null;
    return title;
}

/// What is left there instead of the Task's title, by the same rule as a look
/// goes by. Once both sides agreed on one, MetaWork's goes before all.
fn yieldsTo(task: *const Task) saved_change.Rename.YieldsTo {
    if (task.durable.shared.bindingConst().?.synced != null) return .nobody;
    const by = giver(task);
    if (by.yields(false)) return .anyone;
    return if (by.yields(true)) .user else .nobody;
}

/// Who gave the Task its title. One an earlier version kept without saying may
/// be the user's, and no name of theirs is to be lost: it counts as that. The
/// one the first message made is told by its text then. Where a credential is
/// masked, it is in both.
fn giver(task: *const Task) manage.Giver {
    if (task.durable.title.len == 0) return .nobody;
    if (task.durable.title_by_user) |by_user| if (by_user) return .user;
    if (madeUp(task)) return .nobody;
    return if (task.durable.title_by_user == null) .user else .other;
}

fn madeUp(task: *const Task) bool {
    const first = for (task.durable.runs) |*slot| {
        if (slot.*) |*run| if (run.generation == 1) break run;
    } else return false;
    const made_up = task_policy.automaticTitleCandidate(&first.input) orelse return false;
    return std.mem.eql(u8, task.durable.title, task_policy.boundAutomaticTitle(made_up));
}

fn prepare(self: *Runtime, task: *const Task, binding: *const task_state.shared_session.Binding, change: saved_change.Change) std.mem.Allocator.Error!Prepared {
    var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    self.shared_change_serial += 1;
    const target: saved_change.Target = .{
        .place = .{ .cwd = try arena.dupe(u8, task.durable.workspace_root), .id = binding.session_id },
        .root = try arena.dupe(u8, binding.root),
    };
    const owned: saved_change.Change = switch (change) {
        .rename => |rename| .{ .rename = .{ .title = try arena.dupe(u8, rename.title), .yields_to = rename.yields_to } },
        else => change,
    };
    return .{
        .arena = arena_state.state,
        .allocator = self.allocator,
        .task_id = task.durable.id,
        .serial = self.shared_change_serial,
        .published = binding.published,
        .target = target,
        .change = owned,
    };
}

// Taking the answer.

/// AgentCore's answer in Task's words.
pub fn answerOf(outcome: saved_change.Outcome, published: bool) manage.Answer {
    return switch (outcome) {
        .done => .done,
        .missing => |missing| .{ .missing = .{
            .root = .usable,
            .published = published,
            .deleted = missing.deleted,
        } },
        .in_use => .in_use,
        .handing_over => .handing_over,
        .content_changed => |found| .{ .content_changed = if (found) |version| ContentId.of(version.slice()) else null },
        .titled => .titled,
        .newer_format => .newer_format,
        .busy => .busy,
        .root_unavailable => .{ .root = .unavailable },
        .root_moved => .{ .root = .moved },
        .workspace_missing => .workspace_missing,
        .failed => .failed,
        .unknown => .unknown,
    };
}

pub fn settle(self: *Runtime, prepared: *const Prepared, outcome: saved_change.Outcome, now_ms: i64) Settled {
    const task = find(self, prepared.task_id) orelse return .{};
    const progress = &task.shared_progress;
    const asking = progress.asking orelse return .{};
    if (asking.serial != prepared.serial) return .{};
    progress.asking = null;
    const binding = task.durable.shared.binding() orelse return .{};
    const answer = answerOf(outcome, prepared.published);
    switch (prepared.change) {
        .delete => |*version| return settleDeletion(task, binding, answer, ContentId.of(version.slice()).?),
        .set_archived => |archived| {
            if (asking.by_itself) {
                // The Workspace is still gone, or somebody has the conversation:
                // the next start asks again, or a look has it written. What the
                // user asked for since goes next.
                const synced = if (binding.synced) |*value| value else return .{};
                if (answer != .done) return .{};
                synced.archived = archived;
                return .{ .durable = true };
            }
            if (progress.archive != archived) return .{};
            progress.archive = null;
            switch (manage.afterArchive(answer, binding.synced != null or !prepared.published)) {
                .refuse => |why| {
                    progress.refused = .{ .change = .archive, .why = why };
                    return .{};
                },
                .commit => if (binding.synced) |*synced| {
                    synced.archived = archived;
                },
                .commit_local => {},
            }
            // Only now, and in the same write as what both sides agree on.
            self.applyArchived(task, archived);
            return .{ .durable = true };
        },
        .rename => |rename| switch (manage.afterRename(answer)) {
            .record => {
                const archived = if (binding.synced) |synced| synced.archived else task.durable.archived;
                binding.setSynced(self.allocator, rename.title, archived) catch return .{};
                progress.rename_tried = null;
                return .{ .durable = true };
            },
            .take => {
                // Should it not become the Task's, the same is not asked again.
                progress.rename_tried = .{ .title = std.hash.Wyhash.hash(0, rename.title), .when = .of(task.sharing) };
                return .{ .titled = outcome.titled };
            },
            .not_yet, .wait, .give_up => {
                // An answer from before a turn says nothing of the Task now.
                const now: manage.When = .of(task.sharing);
                progress.rename_tried = if (std.meta.eql(asking.when, now)) .{
                    .title = std.hash.Wyhash.hash(0, rename.title),
                    .when = now,
                    .again_ms = if (answer == .busy and now.code == .idle) now_ms +| busy_retry_ms else null,
                } else null;
                return .{};
            },
        },
    }
}

fn settleDeletion(task: *Task, binding: *task_state.shared_session.Binding, answer: manage.Answer, asked: ContentId) Settled {
    const progress = &task.shared_progress;
    if (task.deletion != .deleting or !binding.deleting) return .{};
    switch (manage.afterDelete(answer, asked)) {
        .remove_task => {
            progress.deletion = .gone;
            return .{ .deletion = true };
        },
        .take_back => |why| {
            binding.deleting = false;
            task.deletion = .idle;
            progress.* = .{
                .asked = progress.asked,
                .refused = .{ .change = .delete, .why = why },
                .found = if (why == .content_changed) answer.content_changed else null,
            };
            return .{ .durable = true };
        },
        .hold => |why| hold(progress, why),
        .again => hold(progress, .no_answer),
    }
    return .{};
}

fn hold(progress: *manage.Progress, why: manage.Why) void {
    progress.deletion = .held;
    progress.refused = .{ .change = .delete, .why = why };
}

/// The job never ran, or MetaWork is quitting. It may have happened: a
/// deletion keeps its mark, and the rest is found by comparing.
pub fn abandon(self: *Runtime, prepared: *const Prepared) void {
    const task = find(self, prepared.task_id) orelse return;
    const asking = task.shared_progress.asking orelse return;
    if (asking.serial != prepared.serial) return;
    _ = settle(self, prepared, .unknown, 0);
}

// Following the other side.

/// What a look at the shared copy says of its title and archive mark.
pub const Told = struct {
    /// Null when it has only the one AgentCore made up from the first message.
    title: ?[]const u8,
    /// Whether a person gave it. MetaWork's own is there as that too.
    title_by_user: bool,
    archived: bool,
};

/// Takes over what the other side changed, and leaves what MetaWork changed to
/// be written. True when the history has something to keep.
pub fn follow(self: *Runtime, task_id: u64, told: Told, max_title_bytes: usize, text: runtime_module.TextProjection) bool {
    const task = find(self, task_id) orelse return false;
    const binding = task.durable.shared.binding() orelse return false;
    const progress = &task.shared_progress;
    // An answer on its way changes what is compared here.
    if (binding.deleting or progress.asking != null or progress.archive != null or task.read_only_history != null) return false;
    progress.title_unseen = false;
    var changed = followTitle(self, task, if (told.title) |title| .{ .text = title, .by_user = told.title_by_user } else null, max_title_bytes, text);
    const synced = if (binding.synced) |*value| value else return changed;
    switch (manage.mergeArchived(task.durable.archived, synced.archived, told.archived)) {
        .none => {},
        .record => {
            synced.archived = told.archived;
            changed = true;
        },
        .push => progress.archive = task.durable.archived,
        .take => if (!runtime_module.archiveBlocked(task)) {
            synced.archived = told.archived;
            self.applyArchived(task, told.archived);
            changed = true;
        },
    }
    return changed;
}

/// Takes over the title AgentCore found when it was asked to write another
/// (`Settled.titled`), unless the user has given one meanwhile. True when the
/// history has something to keep.
pub fn takeTitle(self: *Runtime, task_id: u64, title: *const saved_change.Title, max_title_bytes: usize, text: runtime_module.TextProjection) bool {
    const task = find(self, task_id) orelse return false;
    const binding = task.durable.shared.bindingConst() orelse return false;
    if (binding.deleting or task.shared_progress.asking != null or task.read_only_history != null) return false;
    return followTitle(self, task, .{ .text = title.slice(), .by_user = title.by_user }, max_title_bytes, text);
}

fn followTitle(self: *Runtime, task: *Task, title: ?manage.SharedTitle, max_title_bytes: usize, text: runtime_module.TextProjection) bool {
    const binding = task.durable.shared.binding().?;
    const last_title: ?[]const u8 = if (binding.synced) |synced| synced.title else null;
    switch (manage.mergeTitle(task.durable.title, giver(task), last_title, title)) {
        .none, .push => return false,
        .record => return record(self, task, title.?.text),
        .take => {
            // As a title the user gives: checked and masked the same.
            const before = std.hash.Wyhash.hash(0, task.durable.title);
            self.setTitle(task.durable.id, title.?.text, max_title_bytes, text) catch return false;
            // One that is masked here reads as another every time.
            if (std.hash.Wyhash.hash(0, task.durable.title) == before) return false;
            // Whoever gave it, it was not the user here.
            task.durable.title_by_user = false;
            return record(self, task, manage.sharedTitle(task.durable.title));
        },
    }
}

/// The archive mark both sides last agreed on stays what it was: it is
/// compared on its own. Before that it is the Task's, which changes only once
/// the shared copy has: another one there is the other side's.
fn record(self: *Runtime, task: *Task, title: []const u8) bool {
    const binding = task.durable.shared.binding().?;
    const agreed = if (binding.synced) |synced| synced.archived else task.durable.archived;
    binding.setSynced(self.allocator, title, agreed) catch return false;
    return true;
}

/// What came of the user keeping a Task in MetaWork alone.
pub const KeptAlone = enum {
    kept,
    /// Nothing changed.
    refused,
    /// The Task stays shared, and is marked: its checkpoint, which was to take
    /// the copy's place, is gone or damaged.
    checkpoint_lost,
};

/// The user keeps a Task whose shared copy was deleted elsewhere, or can be
/// opened by nobody any more. Refused unless this one session is known to be
/// so. A copy too large leaves the checkpoint as all there is to go on from,
/// and no Task is shared again, so that file is read first.
pub fn keepUnshared(self: *Runtime, task_id: u64, checkpoints: ?*checkpoint_store.FileStore) KeptAlone {
    const task = find(self, task_id) orelse return .refused;
    if (task.sharing != .viewer) return .refused;
    const left = switch (task.sharing.viewer.remote) {
        .deleted => detach(self, task, .absent),
        .too_large => left: {
            if (!sharing_runtime.checkpointUsable(task)) return .refused;
            const store = checkpoints orelse return .refused;
            store.verify(task.durable.checkpoint.?.blob) catch |err| {
                task.durable.checkpoint_anchor = task_state.CheckpointAnchor.ofFailure(err) orelse return .refused;
                return .checkpoint_lost;
            };
            break :left detach(self, task, .present);
        },
        else => false,
    };
    return if (left) .kept else .refused;
}

/// The Task goes on in MetaWork alone, from its checkpoint, before its shared
/// copy gets too large for anybody to open. AgentCore has let go of it as
/// `let_go_as`. False, and nothing changes, unless the checkpoint is known to
/// have been exported with that very version: what it lacked would be forgotten
/// for good. It has not left yet: `beginLeavingShared` is next, and nothing
/// opens the conversation before that is settled.
pub fn leaveLargeCopy(self: *Runtime, task_id: u64, let_go_as: ContentId) bool {
    const task = find(self, task_id) orelse return false;
    const exported = task.large_copy orelse return false;
    task.large_copy = null;
    task.leaves_large_copy = std.mem.eql(u8, exported.slice(), let_go_as.slice());
    return task.leaves_large_copy;
}

/// The Task is as it will be once it has left its shared copy, for the history
/// to take. The binding is the caller's until `finishLeavingShared`, right
/// after. Null where it stays shared: something came in between, or the
/// checkpoint cannot take the place of the copy.
pub fn beginLeavingShared(self: *Runtime, task_id: u64) ?shared_session.Binding {
    const task = find(self, task_id) orelse return null;
    if (!task.leaves_large_copy) return null;
    task.leaves_large_copy = false;
    const viewer = if (task.sharing == .viewer) &task.sharing.viewer else return null;
    // Somebody else has it, or wrote in it since.
    if (viewer.opening != null or viewer.remote != .free or !std.meta.eql(viewer.disk_hint, viewer.shown_hint)) return null;
    if (task.deletion != .idle or task.shared_progress.asking != null) return null;
    if (!sharing_runtime.checkpointUsable(task) or !sharing_runtime.allSaved(task)) return null;
    return task.durable.shared.leave();
}

/// `left`: the history has it. The copy stays as it is, for MetaCodes to go on
/// with. `later`: nobody can tell yet, or the history is busy; it is asked
/// again. `stays`: the history does not take it, and the next turn tries again.
pub fn finishLeavingShared(self: *Runtime, task_id: u64, binding: shared_session.Binding, outcome: sharing.machine.Leaving) void {
    const task = find(self, task_id).?;
    if (outcome == .left) {
        var gone = binding;
        gone.deinit(self.allocator);
        task.sharing_outgrown = true;
        return sharesNothing(self, task);
    }
    task.durable.shared = .{ .shared = binding };
    task.leaves_large_copy = outcome == .later;
}

fn detach(self: *Runtime, task: *Task, presence: shared_session.Presence) bool {
    if (task.deletion != .idle or task.shared_progress.asking != null) return false;
    if (!task.durable.shared.detach(self.allocator, presence, true)) return false;
    sharesNothing(self, task);
    return true;
}

fn sharesNothing(self: *Runtime, task: *Task) void {
    // What was still to go back into the input stays where it is from now on.
    for (task.durable.runs) |*entry| if (entry.*) |*run| if (run.refusedInput() != null) self.releaseUnsentInput(run);
    task.shared_progress = .{};
    task.shared_tail = null;
    task.shared_unconfirmed = null;
}
