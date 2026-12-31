//! What a Task may do with its shared conversation, as one state.
//!
//! `step` is the only way to change it: an event in, a new state and the
//! actions to carry out. It calls nothing and waits for nothing. Writing is
//! possible exactly while the execution process holds a Session object, so
//! `writer` begins when one was opened and ends with `released`.

const std = @import("std");
const facts = @import("facts.zig");
const opening = @import("opening.zig");
const Answer = facts.Answer;

const ContentId = facts.ContentId;
const Hint = facts.Hint;
const RequestId = facts.RequestId;

pub const takeover_wait_ms: i64 = 10_000;
/// How long the last look before giving up a takeover may take.
pub const last_look_ms: i64 = 2_000;
pub const observation_fresh_ms: i64 = 5_000;
pub const idle_release_ms: i64 = 2 * 60_000;
/// From the open Session to the committed adoption.
pub const sync_limit_ms: i64 = 30_000;
/// Between two tries to destroy a Session that never got past the gate.
pub const release_retry_ms: i64 = 5_000;
pub const confirm_refusals: u8 = 3;
pub const quit_retries: u8 = 3;

pub const State = union(enum) {
    /// Not on screen and no Session. Nothing is looked up.
    closed,
    /// Also what a Task becomes when its Session is gone. Send `unviewed` when
    /// it is not on screen then.
    viewer: Viewer,
    writer: Writer,
};

pub const Remote = union(enum) {
    /// Not looked at yet.
    unobserved,
    free,
    /// Nobody holds it, and somebody else was promised it.
    handing_over: ?facts.ProductName,
    held: facts.Holder,
    deleted,
    /// It is there, nobody has it, and nobody can open it any more
    /// (`facts.max_copy_bytes`).
    too_large,
    root: facts.RootProblem,
    newer_format,
};

pub const Takeover = union(enum) {
    none,
    /// The holder has scheduled prompts that would end: the user is asked.
    confirming: u32,
    /// The request is being written. `cancelled`: withdraw it once it is.
    asking: struct { cancelled: bool = false },
    requesting: struct { id: RequestId, deadline_ms: i64, last_look: bool = false },
    refused: facts.Refusal,
};

/// A message that waits for the conversation to open. It stands for itself
/// and for every message queued behind it. Exactly one `send_message`,
/// `return_message` or `stop_sharing` answers it.
pub const MessageId = u64;

pub const Viewer = struct {
    /// The version on screen. Null until one was read completely.
    shown: ?ContentId = null,
    /// The hint seen before that version was read, and the latest one.
    shown_hint: ?Hint = null,
    disk_hint: ?Hint = null,
    remote: Remote = .unobserved,
    observed_at_ms: ?i64 = null,
    takeover: Takeover = .none,
    /// The Session is being opened. Nothing is held yet.
    opening: ?Opening = null,
    notice: Notice = .none,
    read_failed: bool = false,
    /// AgentCore refused the format. No later look takes that back.
    format_refused: bool = false,
    /// What a session found free would mean.
    expecting: enum { nothing, taken_over, withdrawn } = .nothing,
    /// MetaWork quits: whatever still opens is closed again.
    quitting: bool = false,
};

pub const Opening = struct {
    /// Null until the Host answered `prepare_open`.
    attempt: ?opening.Attempt = null,
    message: ?MessageId = null,
    from_copy: bool = false,
    /// The holder let go for this request of MetaWork's. AgentCore puts it
    /// away once the session is open; whatever else comes of it, MetaWork has to.
    request: ?RequestId = null,
};

/// The last thing worth telling. A new one replaces it.
pub const Notice = enum {
    none,
    /// The holder let go.
    now_free,
    /// The one MetaWork let go for did not take it.
    not_taken_over,
    /// The user withdrew a request that had already been granted.
    already_free,
    /// Somebody else got the session first. The message was not sent.
    lost_race,
    /// New content was loaded instead of sending the message.
    message_returned,
    load_failed,
    copy_unwritable,
    /// The checkpoint cannot be used, and the shared copy may lack a turn: the
    /// user chooses. `open_from_copy` takes the shared copy.
    checkpoint_unusable,
};

pub const Writer = union(enum) {
    /// Opened, and AgentCore refuses every change until the version on
    /// screen is confirmed.
    syncing: Syncing,
    idle: struct { since_ms: i64 },
    busy: Busy,
    yielding: Yielding,
};

pub const Busy = enum { run, compact, awaiting_user, background_job, host_queue, host_busy, share_copy_unsaved };

pub const Syncing = struct {
    way: opening.Way,
    shown: ?ContentId,
    shown_hint: ?Hint = null,
    message: ?MessageId = null,
    replaces_checkpoint: bool = false,
    stage: Stage,
    /// The confirmation was refused at least once: somebody else wrote.
    changed_elsewhere: bool = false,
    refusals: u8 = 0,
    deadline_ms: i64,
    /// What to tell once the Session is gone.
    failure: Notice = .load_failed,
    /// It could not be destroyed. When to try once more: it never got past the
    /// gate, so nothing else can be done with it.
    retry_at_ms: ?i64 = null,

    pub const Stage = enum {
        /// `confirm_synced` is running.
        confirming,
        /// Reading what is new, to confirm it.
        reading,
        /// Confirmed. Reading again, because AgentCore wrote.
        rereading,
        /// The adoption is being committed to history.
        adopting,
        /// The Session is being destroyed. The lock is held until it is.
        leaving,
        leaving_to_quit,
    };
};

pub const LetGo = enum { requested, idle, capacity, model_change, archive, large_copy, quit };

/// What became of leaving the shared copy: the history has it, nobody can tell
/// yet, or the Task stays shared.
pub const Leaving = enum { left, later, stays };

pub const Yielding = struct {
    cause: LetGo,
    request: ?facts.Request = null,
    stage: enum { preparing, closing } = .preparing,
    retries: u8 = 0,
    /// Ask again on the next second.
    retry: bool = false,
    idle_since_ms: i64,
    shown: ?ContentId = null,
    shown_hint: ?Hint = null,
};

pub const Event = union(enum) {
    /// The Task came on screen. Also the first event of a shared Task.
    viewed,
    /// The Task left the screen.
    unviewed,
    /// The shared folder was looked at.
    observed: facts.Observation,
    /// Content was read, all pages of one version. `hint` is the one seen
    /// before reading.
    read: Read,
    read_failed,
    /// Time passed. Sent at least once a second while a deadline runs.
    tick,

    // Taking the session over.
    takeover_pressed,
    /// The user agreed to end the holder's scheduled prompts.
    takeover_confirmed,
    /// Also closes the question about scheduled prompts.
    takeover_cancelled,
    takeover_answered: TakeoverAnswer,

    // Opening. `open` is sent for a message, or null for another change.
    open: ?MessageId,
    /// The user takes the shared copy after `Notice.checkpoint_unusable`.
    open_from_copy,
    /// Answers `prepare_open`.
    open_planned: opening.Plan,
    /// Answers `open_session`.
    open_answered: Answer,
    /// Answers `confirm_synced`.
    confirm_answered: Confirmation,
    /// Answers `adopt`. An unknown outcome is not reported before it is known.
    adopted: bool,

    // Holding.
    /// What keeps the Session busy now; null when nothing does.
    activity: ?Busy,
    /// Somebody asks for the session.
    requested: facts.Request,
    let_go: LetGo,
    /// Answers `prepare_yield`.
    yield_answered: YieldAnswer,
    /// The Session object is gone, and the lock with it.
    released,
    /// The Session object could not be closed.
    release_failed: struct { usable: bool },

    /// The execution process is gone, and every Session with it.
    execution_lost,
    quit,
    /// The Task is no longer shared, or no longer there.
    unshared,
};

pub const Read = struct {
    shown: ContentId,
    hint: ?Hint = null,
    /// It holds something of somebody else that was not on screen before.
    unseen: bool = false,
};

pub const TakeoverAnswer = union(enum) {
    free,
    requested: RequestId,
    refused: facts.Refusal,
};

pub const Wrote = enum { none, repaired, appended_own, initial };

pub const Confirmation = union(enum) {
    synced: struct { content_id: ContentId, wrote: Wrote },
    changed_elsewhere,
    failed: Answer,
};

pub const YieldAnswer = union(enum) {
    /// `hint` is one looked up while the session is still held, so that what
    /// is on screen stays known to be current.
    ready: struct { content_id: ContentId, wakeups: u32 = 0, hint: ?Hint = null },
    refused: enum { run, compact, awaiting_user, background_job, share_copy_unsaved, retry_later, request_cancelled },
    failed: Answer,
};

pub const Action = union(enum) {
    /// Look at the shared folder now, not at the next interval.
    look,
    /// Read what is new and answer with `read` or `read_failed`. One that is
    /// already under way answers a second request too.
    read,
    write_request,
    withdraw_request: RequestId,
    /// Collect the facts, call `opening.plan`, answer with `open_planned`.
    prepare_open: struct { from_copy: bool = false },
    open_session: struct { way: opening.Way, after_ms: u32 },
    confirm_synced: ContentId,
    /// Work out the adoption (`adoption.adopt`) and commit it with the binding.
    adopt: struct { way: opening.Way, shown: ContentId },
    /// First poll, which tells others that this session can be handed over.
    announce,
    export_checkpoint,
    send_message: MessageId,
    return_message: ReturnedMessage,
    /// Destroy the Session without a yield, after any call still running on
    /// it. Nothing was changed through it. Answer with `released`.
    destroy_session,
    decline: struct { id: RequestId, reason: enum { host_queue, host_busy } },
    prepare_yield: ?RequestId,
    /// Store the version, then close the Session as usual.
    close_session: ?ContentId,
    abort_yield,
    /// Tell in the Task that it goes on from the shared copy. What the user had
    /// remembered is the Task's own and stays; only what a version before 0.3.8
    /// left with AgentCore was in the checkpoint. That stays where it is.
    note_from_copy,
    /// Tell in the Task that letting go ended this many scheduled prompts.
    note_wakeups_ended: u32,
    /// Quitting could not save the last turn to the shared copy: log it and
    /// mark the turn.
    note_unsaved,
    /// A new Task cannot be created in the shared folder. Clear its id, tell
    /// it once, and send the message as an unshared Task does.
    stop_sharing: ?MessageId,
    /// Let go of as this version, because it got too large. Go on in MetaWork
    /// alone where nothing is forgotten by that, and answer with `unshared`.
    leave_sharing: ContentId,
};

pub const ReturnedMessage = struct {
    id: MessageId,
    to: enum {
        /// Back into the input, before what was typed since.
        /// See `restoredDraft`.
        draft,
        /// Kept where it can be sent again with one click.
        resend,
    },
};

pub const Actions = struct {
    items: [6]Action = undefined,
    len: usize = 0,

    pub fn slice(self: *const Actions) []const Action {
        return self.items[0..self.len];
    }

    fn add(self: *Actions, action: Action) void {
        self.items[self.len] = action;
        self.len += 1;
    }
};

pub fn step(state: *State, event: Event, now_ms: i64) Actions {
    var out: Actions = .{};
    switch (state.*) {
        .closed => switch (event) {
            .viewed => {
                state.* = .{ .viewer = .{} };
                out.add(.look);
            },
            // A queued message of a Task that is not on screen.
            .open => |message| {
                state.* = .{ .viewer = .{ .opening = .{ .message = message } } };
                out.add(.{ .prepare_open = .{} });
            },
            else => {},
        },
        .viewer => |*viewer| stepViewer(state, viewer, event, now_ms, &out),
        .writer => |*writer| stepWriter(state, writer, event, now_ms, &out),
    }
    return out;
}

fn stepViewer(state: *State, viewer: *Viewer, event: Event, now_ms: i64, out: *Actions) void {
    switch (event) {
        .viewed => out.add(.look),
        .unviewed => {
            withdraw(viewer, .nothing, out);
            // What is under way goes on, and ends in a state of its own.
            if (viewer.opening == null and viewer.takeover == .none) state.* = .closed;
        },
        .quit => {
            withdraw(viewer, .nothing, out);
            returnOpening(viewer, .resend, out);
            viewer.quitting = true;
            if (viewer.opening == null and viewer.takeover == .none) state.* = .closed;
        },
        .unshared => {
            withdraw(viewer, .nothing, out);
            returnOpening(viewer, .resend, out);
            state.* = .closed;
        },
        .observed => |observation| observe(viewer, observation, now_ms, out),
        .read => |read| {
            viewer.shown = read.shown;
            viewer.shown_hint = read.hint;
            viewer.read_failed = false;
            if (viewer.notice == .load_failed) viewer.notice = .none;
        },
        .read_failed => viewer.read_failed = true,
        .tick => switch (viewer.takeover) {
            .requesting => |*request| {
                if (now_ms < request.deadline_ms) return;
                if (!request.last_look) {
                    request.last_look = true;
                    out.add(.look);
                } else if (now_ms >= request.deadline_ms + last_look_ms) refuse(viewer, .no_response, out);
            },
            else => {},
        },
        .takeover_pressed => {
            if (!canTakeOver(viewer, now_ms)) return;
            const wakeups = viewer.remote.held.wakeups;
            if (wakeups > 0) {
                viewer.takeover = .{ .confirming = wakeups };
            } else ask(viewer, out);
        },
        .takeover_confirmed => if (viewer.takeover == .confirming) ask(viewer, out),
        .takeover_cancelled => switch (viewer.takeover) {
            .requesting => {
                withdraw(viewer, .withdrawn, out);
                out.add(.look);
            },
            else => withdraw(viewer, .withdrawn, out),
        },
        .takeover_answered => |answer| {
            if (viewer.takeover != .asking) return;
            const cancelled = viewer.takeover.asking.cancelled;
            viewer.takeover = .none;
            if (viewer.quitting) {
                if (answer == .requested) out.add(.{ .withdraw_request = answer.requested });
                state.* = .closed;
                return;
            }
            switch (answer) {
                .free => {
                    // Whoever was seen to have it has gone since. The opening
                    // is planned from what is known here, and AgentCore says
                    // with the lock whether somebody came in between.
                    viewer.remote = .free;
                    viewer.observed_at_ms = now_ms;
                    if (cancelled) {
                        viewer.notice = .already_free;
                        out.add(.look);
                    } else beginOpen(viewer, null, out);
                },
                .requested => |id| if (cancelled) {
                    out.add(.{ .withdraw_request = id });
                    out.add(.look);
                } else {
                    viewer.takeover = .{ .requesting = .{ .id = id, .deadline_ms = now_ms + takeover_wait_ms } };
                },
                .refused => |reason| {
                    viewer.takeover = if (cancelled) .none else .{ .refused = reason };
                    out.add(.look);
                },
            }
        },
        .open => |message| {
            // Before the first look nothing is known to be new. What is there
            // is read under the lock, and decides about the message.
            const first = viewer.remote == .unobserved and viewer.opening == null and viewer.takeover == .none;
            const ready = first or if (message == null) canChange(viewer, now_ms) else canSend(viewer, now_ms);
            if (ready) return beginOpen(viewer, message, out);
            if (message) |id| out.add(.{ .return_message = .{ .id = id, .to = .resend } });
        },
        .open_from_copy => if (viewer.notice == .checkpoint_unusable and canChange(viewer, now_ms)) {
            beginOpen(viewer, null, out);
            viewer.opening.?.from_copy = true;
            out.items[out.len - 1].prepare_open.from_copy = true;
        },
        .open_planned => |plan| {
            const current = if (viewer.opening) |*value| value else return;
            if (current.attempt != null) return;
            if (viewer.quitting) {
                withdrawOpening(viewer, out);
                state.* = .closed;
                return;
            }
            switch (plan) {
                .open => |attempt| {
                    current.attempt = attempt;
                    out.add(.{ .open_session = .{ .way = attempt.way, .after_ms = 0 } });
                },
                .not_shared, .deleting => failOpen(viewer, .none, out),
                .in_use => {
                    // The look the opening waited for has just said who.
                    if (viewer.remote != .held or viewer.observed_at_ms == null) refusedUnseen(viewer);
                    failOpen(viewer, .lost_race, out);
                },
                .handing_over => {
                    viewer.remote = .{ .handing_over = null };
                    failOpen(viewer, .lost_race, out);
                },
                .newer_format => {
                    viewer.format_refused = true;
                    viewer.remote = .newer_format;
                    failOpen(viewer, .none, out);
                },
                .deleted => {
                    viewer.remote = .deleted;
                    failOpen(viewer, .none, out);
                },
                .too_large => {
                    viewer.remote = .too_large;
                    failOpen(viewer, .none, out);
                },
                .root => |problem| {
                    viewer.remote = .{ .root = problem };
                    failOpen(viewer, .none, out);
                },
            }
        },
        .open_answered => |answer| {
            const current = if (viewer.opening) |*value| value else return;
            const attempt = if (current.attempt) |*value| value else return;
            const tried = attempt.way;
            const next = opening.next(attempt, answer);
            if (next == .opened) {
                var syncing: Syncing = .{
                    .way = attempt.way,
                    .shown = if (attempt.way == .fresh or (attempt.unmade and attempt.way == .checkpoint)) facts.never_saved else viewer.shown,
                    .shown_hint = viewer.shown_hint,
                    .message = current.message,
                    .replaces_checkpoint = attempt.replaces_checkpoint or current.from_copy,
                    .stage = .confirming,
                    .deadline_ms = now_ms + sync_limit_ms,
                };
                if (viewer.quitting) {
                    syncing.stage = .leaving_to_quit;
                    out.add(.destroy_session);
                } else if (syncing.shown) |shown| {
                    out.add(.{ .confirm_synced = shown });
                } else {
                    syncing.stage = .reading;
                    out.add(.read);
                }
                state.* = .{ .writer = .{ .syncing = syncing } };
                return;
            }
            if (viewer.quitting) {
                withdrawOpening(viewer, out);
                state.* = .closed;
                return;
            }
            switch (next) {
                .opened => unreachable,
                .again => |after_ms| {
                    // There is a conversation after all, and it was not read.
                    if ((tried == .fresh or attempt.unmade) and attempt.way == .transcript) viewer.shown = null;
                    out.add(.{ .open_session = .{ .way = attempt.way, .after_ms = after_ms } });
                },
                .in_use => {
                    refusedUnseen(viewer);
                    failOpen(viewer, .lost_race, out);
                },
                .handing_over => {
                    viewer.remote = .{ .handing_over = null };
                    failOpen(viewer, .lost_race, out);
                },
                .newer_format => {
                    viewer.format_refused = true;
                    viewer.remote = .newer_format;
                    failOpen(viewer, .none, out);
                },
                .look_again => {
                    viewer.remote = .unobserved;
                    failOpen(viewer, .none, out);
                },
                .deleted => {
                    viewer.remote = .deleted;
                    failOpen(viewer, .none, out);
                },
                .do_not_share => {
                    out.add(.{ .stop_sharing = current.message });
                    state.* = .closed;
                },
                .failed => |failure| failOpen(viewer, switch (failure) {
                    .copy_unwritable => .copy_unwritable,
                    .checkpoint_unusable => .checkpoint_unusable,
                    .busy, .failed => .load_failed,
                }, out),
            }
        },
        .execution_lost => {
            // The request and the opening died with their caller. The lock
            // was not held, so nothing on disk changed.
            returnOpening(viewer, .resend, out);
            viewer.opening = null;
            viewer.takeover = .none;
            viewer.remote = .unobserved;
            viewer.observed_at_ms = null;
            if (viewer.quitting) {
                state.* = .closed;
            } else out.add(.look);
        },
        .confirm_answered, .adopted, .activity, .requested, .let_go, .yield_answered, .released, .release_failed => {},
    }
}

fn observe(viewer: *Viewer, observation: facts.Observation, now_ms: i64, out: *Actions) void {
    const before = viewer.remote;
    // Only a refused opening said so, and nobody looked who it was.
    const unseen = viewer.observed_at_ms == null;
    const remote = remoteOf(observation);
    viewer.remote = if (viewer.format_refused and (remote == .free or remote == .held)) .newer_format else remote;
    viewer.observed_at_ms = now_ms;
    switch (observation) {
        .present => |present| {
            viewer.disk_hint = present.hint;
            // Made, and nothing said yet: there is nothing to read first.
            if (viewer.shown == null and present.holder == null and present.hint.messages == 0 and present.hint.bytes == 0) {
                viewer.shown = facts.never_saved;
                viewer.shown_hint = present.hint;
            }
            if (viewer.opening == null and !isCurrent(viewer) and present.hint.bytes <= facts.max_copy_bytes) out.add(.read);
        },
        .not_created => {
            viewer.shown = facts.never_saved;
            viewer.shown_hint = .{};
            viewer.disk_hint = .{};
        },
        .deleted, .root => {},
    }
    switch (viewer.remote) {
        .free => {
            switch (viewer.expecting) {
                .taken_over => viewer.notice = .not_taken_over,
                .withdrawn => viewer.notice = .already_free,
                .nothing => if (before == .held) {
                    // It may have been MetaWork itself: then nobody let go.
                    viewer.notice = if (unseen) .none else .now_free;
                },
            }
            viewer.expecting = .nothing;
        },
        .held => {
            viewer.expecting = .nothing;
            switch (viewer.notice) {
                .now_free, .not_taken_over, .already_free => viewer.notice = .none,
                else => {},
            }
        },
        else => {},
    }
    const request = switch (viewer.takeover) {
        .requesting => |request| request,
        .confirming => {
            // The question was about a holder that is no longer there.
            if (viewer.remote != .held or viewer.remote.held.wakeups == 0) viewer.takeover = .none;
            return;
        },
        .refused => {
            if (viewer.remote != .held) viewer.takeover = .none;
            return;
        },
        .none, .asking => return,
    };
    switch (viewer.remote) {
        .free => {
            viewer.takeover = .none;
            beginOpen(viewer, null, out);
            viewer.opening.?.request = request.id;
        },
        .held => |holder| {
            if (observation.present.reply) |reply| if (std.mem.eql(u8, &reply.id, &request.id))
                return refuse(viewer, reply.reason, out);
            switch (holder.phase) {
                .busy => |reason| return refuse(viewer, refusalOf(reason), out),
                .idle, .yielding, .syncing, .unknown => {},
            }
            if (request.last_look) refuse(viewer, .no_response, out);
        },
        .handing_over => refuse(viewer, .request_pending, out),
        .unobserved, .deleted, .too_large, .root, .newer_format => {
            out.add(.{ .withdraw_request = request.id });
            viewer.takeover = .none;
        },
    }
}

/// The request MetaWork waits with, or that the session was let go for.
pub fn requestOf(state: *const State) ?RequestId {
    const viewer = switch (state.*) {
        .viewer => |*viewer| viewer,
        .closed, .writer => return null,
    };
    if (viewer.takeover == .requesting) return viewer.takeover.requesting.id;
    return if (viewer.opening) |current| current.request else null;
}

/// The last look, as `opening.plan` asks for it. Before the first one the
/// binding says what to expect, and AgentCore corrects it.
pub fn observationOf(viewer: *const Viewer, published: bool) facts.Observation {
    const hint = viewer.disk_hint orelse Hint{ .messages = 1, .bytes = 1 };
    return switch (viewer.remote) {
        .unobserved => if (published) .{ .present = .{ .hint = hint } } else .not_created,
        .free => if (published or hint.messages != 0 or hint.bytes != 0) .{ .present = .{ .hint = hint } } else .not_created,
        .too_large => .{ .present = .{ .hint = hint } },
        .held => |holder| .{ .present = .{ .holder = holder, .hint = hint } },
        .handing_over => |product| .{ .present = .{ .request = .{ .id = @splat('0'), .product = product }, .hint = hint } },
        .deleted => .deleted,
        .root => |problem| .{ .root = problem },
        .newer_format => .{ .present = .{ .format_supported = false } },
    };
}

/// What a look says about everybody else. The list of Tasks uses it for rows
/// that are not open.
pub fn remoteOf(observation: facts.Observation) Remote {
    return switch (observation) {
        .root => |problem| .{ .root = problem },
        .deleted => .deleted,
        .not_created => .free,
        .present => |present| {
            if (!present.format_supported) return .newer_format;
            if (present.holder) |holder| return .{ .held = holder };
            if (present.request) |request| if (!request.mine) return .{ .handing_over = request.product };
            // Whoever has it open goes on; once it is let go nobody opens it.
            return if (present.hint.bytes > facts.max_copy_bytes) .too_large else .free;
        },
    };
}

fn refusalOf(reason: facts.BusyReason) facts.Refusal {
    return switch (reason) {
        .run => .run,
        .compact => .compact,
        .awaiting_user => .awaiting_user,
        .background_job => .background_job,
        .migrating => .migrating,
    };
}

fn ask(viewer: *Viewer, out: *Actions) void {
    viewer.takeover = .{ .asking = .{} };
    viewer.notice = .none;
    viewer.expecting = .nothing;
    out.add(.write_request);
}

/// Every way out of a request but the opened session withdraws it.
fn refuse(viewer: *Viewer, reason: facts.Refusal, out: *Actions) void {
    out.add(.{ .withdraw_request = viewer.takeover.requesting.id });
    viewer.takeover = .{ .refused = reason };
}

fn withdraw(viewer: *Viewer, expecting: @FieldType(Viewer, "expecting"), out: *Actions) void {
    switch (viewer.takeover) {
        .asking => |*asking| asking.cancelled = true,
        .requesting => |request| {
            out.add(.{ .withdraw_request = request.id });
            viewer.takeover = .none;
            viewer.expecting = expecting;
        },
        .none, .confirming, .refused => viewer.takeover = .none,
    }
}

fn beginOpen(viewer: *Viewer, message: ?MessageId, out: *Actions) void {
    viewer.opening = .{ .message = message };
    viewer.notice = .none;
    viewer.expecting = .nothing;
    out.add(.{ .prepare_open = .{} });
}

fn returnOpening(viewer: *Viewer, to: @FieldType(ReturnedMessage, "to"), out: *Actions) void {
    if (viewer.opening) |*current| if (current.message) |id| {
        out.add(.{ .return_message = .{ .id = id, .to = to } });
        current.message = null;
    };
}

/// Nobody else gets the session while the request it was let go for is there.
fn withdrawOpening(viewer: *Viewer, out: *Actions) void {
    if (viewer.opening) |*current| if (current.request) |id| {
        out.add(.{ .withdraw_request = id });
        current.request = null;
    };
}

/// AgentCore would not open it, and nobody has looked who has it: it may be
/// nobody any more. Until the look that follows is back, that is being checked.
fn refusedUnseen(viewer: *Viewer) void {
    viewer.remote = .{ .held = .{} };
    viewer.observed_at_ms = null;
}

fn failOpen(viewer: *Viewer, notice: Notice, out: *Actions) void {
    returnOpening(viewer, .resend, out);
    withdrawOpening(viewer, out);
    viewer.opening = null;
    viewer.notice = notice;
    out.add(.look);
}

fn stepWriter(state: *State, writer: *Writer, event: Event, now_ms: i64, out: *Actions) void {
    if (event == .execution_lost) return loseSession(state, writer, out);
    if (event == .open) {
        const id = event.open orelse return;
        // The message found the Session it wanted, or one on its way out.
        out.add(switch (writer.*) {
            .idle, .busy => .{ .send_message = id },
            .syncing, .yielding => .{ .return_message = .{ .id = id, .to = .resend } },
        });
        return;
    }
    switch (writer.*) {
        .syncing => |*syncing| stepSyncing(state, syncing, event, now_ms, out),
        .idle => |idle| switch (event) {
            .activity => |activity| if (activity) |busy| {
                writer.* = .{ .busy = busy };
            },
            .requested => |request| yield(writer, .requested, request, idle.since_ms, out),
            .let_go => |cause| yield(writer, cause, null, idle.since_ms, out),
            .quit => yield(writer, .quit, null, idle.since_ms, out),
            .released => loseSession(state, writer, out),
            .tick => if (now_ms - idle.since_ms >= idle_release_ms) yield(writer, .idle, null, idle.since_ms, out),
            else => {},
        },
        .busy => |busy| switch (event) {
            .activity => |activity| writer.* = if (activity) |reason| .{ .busy = reason } else .{ .idle = .{ .since_ms = now_ms } },
            // AgentCore answers for what it is at itself. It is at rest when
            // it passes a request on: a turn has not begun there yet.
            .requested => |request| out.add(.{ .decline = .{ .id = request.id, .reason = switch (busy) {
                .host_queue, .run, .compact => .host_queue,
                .host_busy, .share_copy_unsaved, .awaiting_user, .background_job => .host_busy,
            } } }),
            // The shutdown sequence sends it once the work has ended.
            .quit => yield(writer, .quit, null, now_ms, out),
            .released => loseSession(state, writer, out),
            else => {},
        },
        .yielding => |*yielding| stepYielding(state, writer, yielding, event, now_ms, out),
    }
}

fn stepSyncing(state: *State, syncing: *Syncing, event: Event, now_ms: i64, out: *Actions) void {
    const leaving = syncing.stage == .leaving or syncing.stage == .leaving_to_quit;
    switch (event) {
        .quit => {
            if (!leaving) leaveSync(syncing, out);
            syncing.stage = .leaving_to_quit;
            if (syncing.retry_at_ms != null) syncing.retry_at_ms = now_ms;
        },
        .released => {
            const quitting = syncing.stage == .leaving_to_quit;
            const failure = syncing.failure;
            returnSyncing(syncing, .resend, out);
            state.* = if (quitting) .closed else .{ .viewer = .{ .notice = failure } };
            if (!quitting) out.add(.look);
        },
        .release_failed => if (leaving) {
            syncing.retry_at_ms = now_ms + release_retry_ms;
        },
        .tick => {
            if (leaving) {
                if (now_ms < syncing.retry_at_ms orelse return) return;
                syncing.retry_at_ms = null;
                out.add(.destroy_session);
                return;
            }
            // A commit under way is waited for: its outcome must be known.
            if (syncing.stage != .adopting and now_ms >= syncing.deadline_ms) leaveSync(syncing, out);
        },
        .confirm_answered => |confirmation| {
            if (syncing.stage != .confirming) return;
            switch (confirmation) {
                .synced => |synced| {
                    syncing.shown = synced.content_id;
                    switch (synced.wrote) {
                        .none, .initial => beginAdoption(syncing, out),
                        .repaired, .appended_own => {
                            syncing.stage = .rereading;
                            out.add(.read);
                        },
                    }
                },
                .changed_elsewhere => {
                    // What was typed answers something else than what is there.
                    syncing.changed_elsewhere = true;
                    returnSyncing(syncing, .draft, out);
                    syncing.refusals += 1;
                    if (syncing.refusals == confirm_refusals) return leaveSync(syncing, out);
                    syncing.stage = .reading;
                    out.add(.read);
                },
                .failed => |answer| {
                    if (answer == .io_failed) syncing.failure = .copy_unwritable;
                    leaveSync(syncing, out);
                },
            }
        },
        .read => |read| switch (syncing.stage) {
            .reading => {
                if (syncing.shown == null and read.unseen) {
                    syncing.changed_elsewhere = true;
                    returnSyncing(syncing, .draft, out);
                }
                syncing.shown = read.shown;
                syncing.shown_hint = read.hint;
                syncing.stage = .confirming;
                out.add(.{ .confirm_synced = read.shown });
            },
            .rereading => {
                syncing.shown = read.shown;
                syncing.shown_hint = read.hint;
                beginAdoption(syncing, out);
            },
            else => {},
        },
        .read_failed => if (syncing.stage == .reading or syncing.stage == .rereading) leaveSync(syncing, out),
        .adopted => |committed| {
            if (syncing.stage != .adopting) return;
            if (!committed) return leaveSync(syncing, out);
            const message = syncing.message;
            const from_copy = syncing.replaces_checkpoint;
            state.* = .{ .writer = .{ .busy = .host_busy } };
            out.add(.announce);
            if (from_copy) out.add(.note_from_copy);
            if (message) |id| out.add(.{ .send_message = id });
            out.add(.export_checkpoint);
        },
        // AgentCore refuses by itself until the version is confirmed. From
        // then on it takes requests, however long the history takes. One that
        // is given up goes to whoever asks as it closes.
        .requested => |request| if (!leaving) out.add(.{ .decline = .{ .id = request.id, .reason = if (syncing.message != null) .host_queue else .host_busy } }),
        else => {},
    }
}

fn beginAdoption(syncing: *Syncing, out: *Actions) void {
    syncing.stage = .adopting;
    out.add(.{ .adopt = .{ .way = syncing.way, .shown = syncing.shown.? } });
}

fn returnSyncing(syncing: *Syncing, to: @FieldType(ReturnedMessage, "to"), out: *Actions) void {
    const id = syncing.message orelse return;
    syncing.message = null;
    out.add(.{ .return_message = .{ .id = id, .to = to } });
}

/// Letting go of a Session that never got past the gate: no yield, which
/// AgentCore would put off for as long as the gate is shut.
fn leaveSync(syncing: *Syncing, out: *Actions) void {
    returnSyncing(syncing, .resend, out);
    syncing.stage = .leaving;
    out.add(.destroy_session);
}

fn yield(writer: *Writer, cause: LetGo, request: ?facts.Request, idle_since_ms: i64, out: *Actions) void {
    writer.* = .{ .yielding = .{ .cause = cause, .request = request, .idle_since_ms = idle_since_ms } };
    out.add(.{ .prepare_yield = if (request) |value| value.id else null });
}

fn stepYielding(state: *State, writer: *Writer, yielding: *Yielding, event: Event, now_ms: i64, out: *Actions) void {
    switch (event) {
        .quit => yielding.cause = .quit,
        .yield_answered => |answer| {
            if (yielding.stage != .preparing) return;
            const quitting = yielding.cause == .quit;
            switch (answer) {
                .ready => |ready| {
                    yielding.stage = .closing;
                    yielding.shown = ready.content_id;
                    yielding.shown_hint = ready.hint;
                    if (ready.wakeups > 0) out.add(.{ .note_wakeups_ended = ready.wakeups });
                    out.add(.{ .close_session = ready.content_id });
                },
                .refused => |reason| {
                    if (quitting) {
                        if (reason == .retry_later and yielding.retries < quit_retries) {
                            yielding.retries += 1;
                            yielding.retry = true;
                            return;
                        }
                        // Quitting never waits for the shared copy.
                        if (reason == .share_copy_unsaved) out.add(.note_unsaved);
                        yielding.stage = .closing;
                        out.add(.{ .close_session = null });
                        return;
                    }
                    const since_ms = yielding.idle_since_ms;
                    writer.* = switch (reason) {
                        .retry_later, .request_cancelled => .{ .idle = .{ .since_ms = since_ms } },
                        .run => .{ .busy = .run },
                        .compact => .{ .busy = .compact },
                        .awaiting_user => .{ .busy = .awaiting_user },
                        .background_job => .{ .busy = .background_job },
                        .share_copy_unsaved => .{ .busy = .share_copy_unsaved },
                    };
                },
                .failed => if (quitting) {
                    yielding.stage = .closing;
                    out.add(.{ .close_session = null });
                } else {
                    writer.* = .{ .busy = .host_busy };
                },
            }
        },
        .tick => if (yielding.retry) {
            yielding.retry = false;
            out.add(.{ .prepare_yield = null });
        },
        .released => {
            if (yielding.cause == .quit) {
                state.* = .closed;
                return;
            }
            const was = yielding.*;
            // Not for somebody who asked: the conversation is theirs now, and
            // gets another turn here before it is asked about again.
            if (was.cause == .large_copy) if (was.shown) |shown| out.add(.{ .leave_sharing = shown });
            state.* = .{ .viewer = .{
                .shown = was.shown,
                .shown_hint = was.shown_hint,
                .disk_hint = was.shown_hint,
                .remote = if (was.request) |request| .{ .handing_over = request.product } else .free,
                .observed_at_ms = now_ms,
                .expecting = if (was.request == null) .nothing else .taken_over,
            } };
            out.add(.look);
        },
        .release_failed => |failure| {
            if (failure.usable and yielding.cause != .quit) {
                out.add(.abort_yield);
                writer.* = .{ .idle = .{ .since_ms = now_ms } };
            } else if (yielding.cause != .quit) {
                writer.* = .{ .busy = .host_busy };
            }
        },
        else => {},
    }
}

fn loseSession(state: *State, writer: *Writer, out: *Actions) void {
    const quitting = switch (writer.*) {
        .syncing => |*syncing| quitting: {
            returnSyncing(syncing, .resend, out);
            break :quitting syncing.stage == .leaving_to_quit;
        },
        .yielding => |yielding| yielding.cause == .quit,
        .idle, .busy => false,
    };
    // Somebody else may write from now on. What is on screen is read again.
    state.* = if (quitting) .closed else .{ .viewer = .{} };
    if (!quitting) out.add(.look);
}

/// The state codes of the design, one per thing the user can see.
pub const Code = enum { closed, free, held_idle, held_busy, held_unsupported, handing_over, requesting, deleted, too_large, unavailable, syncing, idle, busy, yielding };

pub fn codeOf(state: State) Code {
    return switch (state) {
        .closed => .closed,
        .viewer => |viewer| if (viewer.takeover == .requesting) .requesting else codeOfRemote(viewer.remote),
        .writer => |writer| switch (writer) {
            .syncing => .syncing,
            .idle => .idle,
            .busy => .busy,
            .yielding => .yielding,
        },
    };
}

pub fn codeOfRemote(remote: Remote) Code {
    return switch (remote) {
        .free => .free,
        .handing_over => .handing_over,
        .deleted => .deleted,
        .too_large => .too_large,
        .unobserved, .root => .unavailable,
        .newer_format => .held_unsupported,
        .held => |holder| {
            if (!holder.can_hand_over or holder.phase == .unknown) return .held_unsupported;
            return if (holder.phase == .idle) .held_idle else .held_busy;
        },
    };
}

/// What the user may start now. Typing is always allowed.
pub const Controls = struct {
    send: bool = false,
    /// Null: the button is not shown. False: shown and disabled.
    take_over: ?bool = null,
    rename: bool = false,
    archive: bool = false,
    delete: bool = false,
    /// Compact, edit and resend, retry, change the model or the approval mode.
    change: bool = false,
    copy: bool = false,
};

pub fn controlsOf(state: State, now_ms: i64) Controls {
    switch (state) {
        .closed => return .{},
        .viewer => |*viewer| {
            const change = canChange(viewer, now_ms);
            return .{
                .send = canSend(viewer, now_ms),
                .take_over = switch (codeOf(state)) {
                    .held_idle => canTakeOver(viewer, now_ms),
                    .held_busy, .requesting => false,
                    else => null,
                },
                .rename = change,
                // AgentCore marks one without reading it, however large it is.
                .archive = change or (viewer.remote == .too_large and isSettled(viewer, now_ms)),
                // One that is not there takes nothing with it, whether or not
                // AgentCore can say that somebody deleted it.
                .delete = change or viewer.remote == .deleted or std.meta.eql(viewer.remote, .{ .root = .emptied }),
                .change = canSend(viewer, now_ms),
                .copy = viewer.remote != .deleted,
            };
        },
        .writer => |writer| return switch (writer) {
            .syncing, .yielding => .{},
            .idle => .{ .send = true, .rename = true, .archive = true, .delete = true, .change = true, .copy = true },
            // Renaming waits for idle on the shared side; deleting stops the
            // work first; `change` follows the rules of a Task at work.
            .busy => .{ .send = true, .rename = true, .delete = true, .change = true, .copy = true },
        },
    }
}

/// The last look is too old to act on. What is on screen may stand for longer
/// (`shown.behind`).
pub fn isStale(viewer: *const Viewer, now_ms: i64) bool {
    return isOlderThan(viewer, now_ms, observation_fresh_ms);
}

/// Whether the last look was longer ago than `limit_ms`, or there was none.
pub fn isOlderThan(viewer: *const Viewer, now_ms: i64, limit_ms: i64) bool {
    const at = viewer.observed_at_ms orelse return true;
    return now_ms - at > limit_ms;
}

/// Everything new is on screen.
pub fn isCurrent(viewer: *const Viewer) bool {
    return viewer.shown != null and viewer.shown_hint != null and std.meta.eql(viewer.shown_hint, viewer.disk_hint);
}

fn canChange(viewer: *const Viewer, now_ms: i64) bool {
    return viewer.remote == .free and isSettled(viewer, now_ms);
}

/// Nothing is under way with it, and the last look still stands.
fn isSettled(viewer: *const Viewer, now_ms: i64) bool {
    if (viewer.takeover == .asking or viewer.takeover == .requesting) return false;
    return !viewer.format_refused and viewer.opening == null and !isStale(viewer, now_ms);
}

fn canSend(viewer: *const Viewer, now_ms: i64) bool {
    return canChange(viewer, now_ms) and isCurrent(viewer);
}

fn canTakeOver(viewer: *const Viewer, now_ms: i64) bool {
    if (viewer.opening != null or viewer.format_refused or isStale(viewer, now_ms)) return false;
    if (codeOfRemote(viewer.remote) != .held_idle) return false;
    return viewer.takeover == .none or viewer.takeover == .refused;
}

/// The input after messages came back: what was sent, in order, and then what
/// was typed since. Not a byte of either is dropped.
pub fn restoredDraft(allocator: std.mem.Allocator, returned: []const []const u8, draft: []const u8) std.mem.Allocator.Error![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(allocator);
    for (returned) |message| {
        if (text.items.len > 0) try text.appendSlice(allocator, "\n\n");
        try text.appendSlice(allocator, message);
    }
    if (draft.len > 0) {
        if (text.items.len > 0) try text.appendSlice(allocator, "\n\n");
        try text.appendSlice(allocator, draft);
    }
    return text.toOwnedSlice(allocator);
}

const testing = std.testing;

const Walk = struct {
    state: State = .closed,
    now_ms: i64 = 1_000,

    fn send(self: *Walk, event: Event, expected: []const Action) !void {
        const actions = step(&self.state, event, self.now_ms);
        try testing.expectEqualDeep(expected, actions.slice());
    }

    fn expect(self: *const Walk, code: Code) !void {
        try testing.expectEqual(code, codeOf(self.state));
    }

    /// On screen, read, and nobody else there.
    fn free() !Walk {
        var walk: Walk = .{};
        try walk.send(.viewed, &.{.look});
        try walk.send(.{ .observed = seen(null) }, &.{.read});
        try walk.send(.{ .read = .{ .shown = version("4:a:b"), .hint = test_hint } }, &.{});
        try walk.expect(.free);
        return walk;
    }

    /// `Walk.free`, and then the session is opened for `message`.
    fn syncing(message: ?MessageId) !Walk {
        var walk = try Walk.free();
        try walk.send(.{ .open = message }, &.{.{ .prepare_open = .{} }});
        try walk.send(.{ .open_planned = .{ .open = .init(.checkpoint, true) } }, &.{.{ .open_session = .{ .way = .checkpoint, .after_ms = 0 } }});
        try walk.send(.{ .open_answered = .done }, &.{.{ .confirm_synced = version("4:a:b") }});
        try walk.expect(.syncing);
        return walk;
    }

    fn idle() !Walk {
        var walk = try Walk.syncing(null);
        try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .checkpoint, .shown = version("4:a:b") } }});
        try walk.send(.{ .adopted = true }, &.{ .announce, .export_checkpoint });
        try walk.expect(.busy);
        try walk.send(.{ .activity = null }, &.{});
        try walk.expect(.idle);
        return walk;
    }

    fn requesting() !Walk {
        var walk = try Walk.free();
        try walk.send(.{ .observed = seen(other) }, &.{});
        try walk.send(.takeover_pressed, &.{.write_request});
        try walk.send(.{ .takeover_answered = .{ .requested = request_id } }, &.{});
        try walk.expect(.requesting);
        return walk;
    }
};

const request_id: RequestId = "0123456789abcdef".*;
const test_hint: Hint = .{ .messages = 4, .modified_ns = 9, .bytes = 400 };
const metacodes = facts.ProductName.of("metacodes").?;
const other: facts.Holder = .{ .product = metacodes, .pid = 4821, .phase = .idle, .can_hand_over = true };

fn version(text: []const u8) ContentId {
    return ContentId.of(text).?;
}

fn seen(holder: ?facts.Holder) facts.Observation {
    return .{ .present = .{ .holder = holder, .hint = test_hint } };
}

fn tooLarge(holder: ?facts.Holder) facts.Observation {
    var large = seen(holder);
    large.present.hint.bytes = facts.max_copy_bytes + 1;
    return large;
}

fn busyWith(reason: facts.BusyReason) facts.Holder {
    var holder = other;
    holder.phase = .{ .busy = reason };
    return holder;
}

test "a look decides the state and what may be started" {
    const Case = struct { observation: facts.Observation, code: Code, controls: Controls };
    var syncing = other;
    syncing.phase = .syncing;
    var yielding = other;
    yielding.phase = .yielding;
    var old = other;
    old.can_hand_over = false;
    var silent = other;
    silent.phase = .unknown;
    const locked: Controls = .{ .copy = true };
    const waiting: Controls = .{ .take_over = false, .copy = true };
    for ([_]Case{
        .{ .observation = seen(null), .code = .free, .controls = .{ .send = true, .rename = true, .archive = true, .delete = true, .change = true, .copy = true } },
        .{ .observation = seen(other), .code = .held_idle, .controls = .{ .take_over = true, .copy = true } },
        .{ .observation = seen(busyWith(.run)), .code = .held_busy, .controls = waiting },
        .{ .observation = seen(busyWith(.migrating)), .code = .held_busy, .controls = waiting },
        .{ .observation = seen(syncing), .code = .held_busy, .controls = waiting },
        .{ .observation = seen(yielding), .code = .held_busy, .controls = waiting },
        .{ .observation = seen(old), .code = .held_unsupported, .controls = locked },
        .{ .observation = seen(silent), .code = .held_unsupported, .controls = locked },
        .{ .observation = .{ .present = .{ .hint = test_hint, .request = .{ .id = request_id, .product = metacodes } } }, .code = .handing_over, .controls = locked },
        .{ .observation = .{ .present = .{ .hint = test_hint, .request = .{ .id = request_id, .mine = true } } }, .code = .free, .controls = .{ .send = true, .rename = true, .archive = true, .delete = true, .change = true, .copy = true } },
        .{ .observation = .{ .present = .{ .hint = test_hint, .format_supported = false } }, .code = .held_unsupported, .controls = locked },
        .{ .observation = .deleted, .code = .deleted, .controls = .{ .delete = true } },
        // Whoever has it open goes on with it, however large it is.
        .{ .observation = tooLarge(null), .code = .too_large, .controls = .{ .archive = true, .copy = true } },
        .{ .observation = tooLarge(other), .code = .held_idle, .controls = .{ .take_over = true, .copy = true } },
        // Nothing is removed while the folder itself is the problem.
        .{ .observation = .{ .root = .unavailable }, .code = .unavailable, .controls = locked },
        .{ .observation = .{ .root = .moved }, .code = .unavailable, .controls = locked },
        .{ .observation = .{ .root = .emptied }, .code = .unavailable, .controls = .{ .copy = true, .delete = true } },
    }) |case| {
        var walk = try Walk.free();
        try walk.send(.{ .observed = case.observation }, &.{});
        try walk.expect(case.code);
        try testing.expectEqual(case.controls, controlsOf(walk.state, walk.now_ms));
    }
}

test "a Task whose session was never made can send at once" {
    for ([_]facts.Observation{ .not_created, .{ .present = .{} } }) |observation| {
        var walk: Walk = .{};
        try walk.send(.viewed, &.{.look});
        try testing.expect(!controlsOf(walk.state, walk.now_ms).send);
        try walk.send(.{ .observed = observation }, &.{});
        try walk.expect(.free);
        try testing.expect(controlsOf(walk.state, walk.now_ms).send);
        try testing.expectEqual(Notice.none, walk.state.viewer.notice);
    }
}

test "nothing is sent before what is new is on screen, or on an old look" {
    var walk = try Walk.free();
    var newer = seen(null);
    newer.present.hint.messages = 6;
    try walk.send(.{ .observed = newer }, &.{.read});
    try testing.expect(!controlsOf(walk.state, walk.now_ms).send);
    // Renaming does not depend on what is on screen.
    try testing.expect(controlsOf(walk.state, walk.now_ms).rename);
    try walk.send(.{ .open = 7 }, &.{.{ .return_message = .{ .id = 7, .to = .resend } }});
    try walk.send(.read_failed, &.{});
    try testing.expect(walk.state.viewer.read_failed);
    try walk.send(.{ .observed = newer }, &.{.read});
    try walk.send(.{ .read = .{ .shown = version("6:a:b"), .hint = newer.present.hint, .unseen = true } }, &.{});
    try testing.expect(controlsOf(walk.state, walk.now_ms).send);

    walk.now_ms += observation_fresh_ms;
    try testing.expect(controlsOf(walk.state, walk.now_ms).send);
    walk.now_ms += 1;
    try testing.expect(isStale(&walk.state.viewer, walk.now_ms));
    try testing.expect(!controlsOf(walk.state, walk.now_ms).send);
}

test "a message goes out only after the version on screen was confirmed" {
    var walk = try Walk.syncing(7);
    try testing.expectEqual(Controls{}, controlsOf(walk.state, walk.now_ms));
    try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .checkpoint, .shown = version("4:a:b") } }});
    try walk.expect(.syncing);
    try walk.send(.{ .adopted = true }, &.{ .announce, .{ .send_message = 7 }, .export_checkpoint });
    try walk.expect(.busy);
}

test "what AgentCore wrote on confirming is read before it is adopted" {
    for ([_]Wrote{ .repaired, .appended_own }) |wrote| {
        var walk = try Walk.syncing(7);
        try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("6:a:b"), .wrote = wrote } } }, &.{.read});
        try walk.expect(.syncing);
        try walk.send(.{ .read = .{ .shown = version("6:a:b"), .hint = test_hint } }, &.{.{ .adopt = .{ .way = .checkpoint, .shown = version("6:a:b") } }});
        try walk.send(.{ .adopted = true }, &.{ .announce, .{ .send_message = 7 }, .export_checkpoint });
    }
}

test "a message written before the other's last turn goes back to the draft" {
    var walk = try Walk.syncing(7);
    try walk.send(.{ .confirm_answered = .changed_elsewhere }, &.{ .{ .return_message = .{ .id = 7, .to = .draft } }, .read });
    try walk.send(.{ .read = .{ .shown = version("6:c:d"), .hint = test_hint, .unseen = true } }, &.{.{ .confirm_synced = version("6:c:d") }});
    try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("6:c:d"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .checkpoint, .shown = version("6:c:d") } }});
    // The Session is kept, and nothing is sent through it.
    try walk.send(.{ .adopted = true }, &.{ .announce, .export_checkpoint });
    try walk.expect(.busy);
}

test "three refused confirmations in a row end the opening" {
    var walk = try Walk.syncing(7);
    try walk.send(.{ .confirm_answered = .changed_elsewhere }, &.{ .{ .return_message = .{ .id = 7, .to = .draft } }, .read });
    try walk.send(.{ .read = .{ .shown = version("6:c:d") } }, &.{.{ .confirm_synced = version("6:c:d") }});
    try walk.send(.{ .confirm_answered = .changed_elsewhere }, &.{.read});
    try walk.send(.{ .read = .{ .shown = version("8:c:d") } }, &.{.{ .confirm_synced = version("8:c:d") }});
    try walk.send(.{ .confirm_answered = .changed_elsewhere }, &.{.destroy_session});
    // The lock is held until the Session is gone.
    try walk.expect(.syncing);
    try walk.send(.released, &.{.look});
    try testing.expectEqual(Notice.load_failed, walk.state.viewer.notice);
}

test "every way synchronizing fails gives the message back and the lock up" {
    const Case = struct { before: []const Event, event: Event, late_ms: i64 = 0, to: @FieldType(ReturnedMessage, "to") = .resend, notice: Notice = .load_failed };
    const synced: Event = .{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .appended_own } } };
    const read: Event = .{ .read = .{ .shown = version("6:a:b") } };
    for ([_]Case{
        .{ .before = &.{}, .event = .{ .confirm_answered = .{ .failed = .io_failed } }, .notice = .copy_unwritable },
        .{ .before = &.{}, .event = .{ .confirm_answered = .{ .failed = .in_use } } },
        .{ .before = &.{}, .event = .{ .confirm_answered = .{ .failed = .failed } } },
        .{ .before = &.{}, .event = .tick, .late_ms = sync_limit_ms },
        .{ .before = &.{.{ .confirm_answered = .changed_elsewhere }}, .event = .read_failed, .to = .draft },
        .{ .before = &.{synced}, .event = .read_failed },
        .{ .before = &.{synced}, .event = .tick, .late_ms = sync_limit_ms },
        .{ .before = &.{ synced, read }, .event = .{ .adopted = false } },
    }) |case| {
        var walk = try Walk.syncing(7);
        var returned: ?ReturnedMessage = null;
        for (case.before) |event| for (step(&walk.state, event, walk.now_ms).slice()) |action| {
            if (action == .return_message) returned = action.return_message;
        };
        walk.now_ms += case.late_ms;
        var destroyed = false;
        for (step(&walk.state, case.event, walk.now_ms).slice()) |action| switch (action) {
            .return_message => |message| returned = message,
            .destroy_session => destroyed = true,
            else => return error.UnexpectedAction,
        };
        try testing.expect(destroyed);
        try testing.expectEqual(ReturnedMessage{ .id = 7, .to = case.to }, returned.?);
        // A late answer changes nothing.
        try walk.send(synced, &.{});
        try walk.send(.released, &.{.look});
        try testing.expectEqual(case.notice, walk.state.viewer.notice);
        try testing.expect(walk.state.viewer.shown == null);
    }
}

test "the time limit does not cut off a commit whose outcome is open" {
    var walk = try Walk.syncing(7);
    try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .checkpoint, .shown = version("4:a:b") } }});
    walk.now_ms += 10 * sync_limit_ms;
    try walk.send(.tick, &.{});
    try walk.send(.{ .adopted = true }, &.{ .announce, .{ .send_message = 7 }, .export_checkpoint });
}

test "who asks while a conversation is being opened is told why it stays" {
    const asked: facts.Request = .{ .id = request_id, .product = metacodes };
    for ([_]?MessageId{ 7, null }) |message| {
        var walk = try Walk.syncing(message);
        const declined: []const Action = &.{.{ .decline = .{ .id = request_id, .reason = if (message != null) .host_queue else .host_busy } }};
        try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .repaired } } }, &.{.read});
        try walk.send(.{ .requested = asked }, declined);
        try walk.send(.{ .read = .{ .shown = version("4:a:b"), .hint = test_hint } }, &.{.{ .adopt = .{ .way = .checkpoint, .shown = version("4:a:b") } }});
        try walk.send(.{ .requested = asked }, declined);
        try walk.expect(.syncing);
    }
    // One that is given up goes to whoever asks as it closes.
    var walk = try Walk.syncing(null);
    try walk.send(.quit, &.{.destroy_session});
    try walk.send(.{ .requested = asked }, &.{});
}

test "a Session that cannot be destroyed while synchronizing is destroyed again, until it is gone" {
    var walk = try Walk.syncing(7);
    try walk.send(.{ .confirm_answered = .{ .failed = .io_failed } }, &.{ .{ .return_message = .{ .id = 7, .to = .resend } }, .destroy_session });
    // Nothing to do while it is under way, however long that takes.
    walk.now_ms += sync_limit_ms;
    try walk.send(.tick, &.{});
    for (0..3) |_| {
        try walk.send(.{ .release_failed = .{ .usable = true } }, &.{});
        try walk.expect(.syncing);
        walk.now_ms += release_retry_ms - 1;
        try walk.send(.tick, &.{});
        walk.now_ms += 1;
        try walk.send(.tick, &.{.destroy_session});
        try walk.send(.tick, &.{});
    }
    // Quitting does not wait for the next try.
    var quitting = walk;
    try quitting.send(.{ .release_failed = .{ .usable = false } }, &.{});
    try quitting.send(.quit, &.{});
    try quitting.send(.tick, &.{.destroy_session});
    try quitting.send(.released, &.{});
    try quitting.expect(.closed);

    try walk.send(.released, &.{.look});
    try testing.expectEqual(Notice.copy_unwritable, walk.state.viewer.notice);
}

test "quitting while synchronizing destroys the Session without a yield" {
    var walk = try Walk.syncing(7);
    try walk.send(.quit, &.{ .{ .return_message = .{ .id = 7, .to = .resend } }, .destroy_session });
    try walk.send(.quit, &.{});
    try walk.send(.released, &.{});
    try walk.expect(.closed);

    // And when the Session was still being opened.
    walk = try Walk.free();
    try walk.send(.{ .open = 8 }, &.{.{ .prepare_open = .{} }});
    try walk.send(.{ .open_planned = .{ .open = .init(.transcript, true) } }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
    try walk.send(.quit, &.{.{ .return_message = .{ .id = 8, .to = .resend } }});
    try walk.send(.{ .open_answered = .done }, &.{.destroy_session});
    try walk.send(.released, &.{});
    try walk.expect(.closed);
}

test "opening that is refused leaves a viewer and the message to send again" {
    const Case = struct { answer: Answer, code: Code, notice: Notice };
    for ([_]Case{
        .{ .answer = .in_use, .code = .held_unsupported, .notice = .lost_race },
        .{ .answer = .handing_over, .code = .handing_over, .notice = .lost_race },
        .{ .answer = .newer_format, .code = .held_unsupported, .notice = .none },
        .{ .answer = .refused, .code = .unavailable, .notice = .none },
        .{ .answer = .failed, .code = .free, .notice = .load_failed },
    }) |case| {
        var walk = try Walk.free();
        try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
        try walk.send(.{ .open_planned = .{ .open = .init(.checkpoint, true) } }, &.{.{ .open_session = .{ .way = .checkpoint, .after_ms = 0 } }});
        try walk.send(.{ .open_answered = case.answer }, &.{ .{ .return_message = .{ .id = 7, .to = .resend } }, .look });
        try walk.expect(case.code);
        try testing.expectEqual(case.notice, walk.state.viewer.notice);
    }
}

test "a checkpoint that cannot be used" {
    // The shared copy is whole: it is opened, and the user is told.
    var walk = try Walk.free();
    try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
    var attempt: opening.Attempt = .init(.checkpoint, true);
    attempt.copy_is_whole = true;
    try walk.send(.{ .open_planned = .{ .open = attempt } }, &.{.{ .open_session = .{ .way = .checkpoint, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .checkpoint_unusable }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .done }, &.{.{ .confirm_synced = version("4:a:b") }});
    try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .transcript, .shown = version("4:a:b") } }});
    try walk.send(.{ .adopted = true }, &.{ .announce, .note_from_copy, .{ .send_message = 7 }, .export_checkpoint });

    // It may lack a turn: nothing is replaced before the user says so.
    walk = try Walk.free();
    try walk.send(.open_from_copy, &.{});
    try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
    try walk.send(.{ .open_planned = .{ .open = .init(.checkpoint, true) } }, &.{.{ .open_session = .{ .way = .checkpoint, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .checkpoint_unusable }, &.{ .{ .return_message = .{ .id = 7, .to = .resend } }, .look });
    try walk.send(.{ .observed = seen(null) }, &.{});
    try testing.expectEqual(Notice.checkpoint_unusable, walk.state.viewer.notice);
    try walk.send(.open_from_copy, &.{.{ .prepare_open = .{ .from_copy = true } }});
    try walk.send(.{ .open_planned = .{ .open = .init(.transcript, true) } }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .done }, &.{.{ .confirm_synced = version("4:a:b") }});
    try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .transcript, .shown = version("4:a:b") } }});
    try walk.send(.{ .adopted = true }, &.{ .announce, .note_from_copy, .export_checkpoint });
}

test "a newer format stays read-only however often it is looked at" {
    var walk = try Walk.free();
    try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
    try walk.send(.{ .open_planned = .{ .open = .init(.transcript, true) } }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .newer_format }, &.{ .{ .return_message = .{ .id = 7, .to = .resend } }, .look });
    for ([_]?facts.Holder{ null, other, null }) |holder| {
        try walk.send(.{ .observed = seen(holder) }, &.{});
        try testing.expectEqual(Remote.newer_format, walk.state.viewer.remote);
        try testing.expectEqual(Controls{ .copy = true }, controlsOf(walk.state, walk.now_ms));
    }
}

test "a new Task the shared folder cannot take goes on without sharing" {
    var walk: Walk = .{};
    try walk.send(.viewed, &.{.look});
    try walk.send(.{ .observed = .not_created }, &.{});
    try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
    try walk.send(.{ .open_planned = .{ .open = .init(.fresh, false) } }, &.{.{ .open_session = .{ .way = .fresh, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .io_failed }, &.{.{ .open_session = .{ .way = .fresh, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .io_failed }, &.{.{ .stop_sharing = 7 }});
    try walk.expect(.closed);
}

test "a queued message of a Task off screen waits for the user when there is news" {
    for ([_]bool{ false, true }) |unseen| {
        var walk: Walk = .{};
        try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
        try walk.send(.{ .open_planned = .{ .open = .init(.transcript, true) } }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
        try walk.send(.{ .open_answered = .done }, &.{.read});
        const read: Event = .{ .read = .{ .shown = version("6:a:b"), .unseen = unseen } };
        if (unseen) {
            try walk.send(read, &.{ .{ .return_message = .{ .id = 7, .to = .draft } }, .{ .confirm_synced = version("6:a:b") } });
        } else try walk.send(read, &.{.{ .confirm_synced = version("6:a:b") }});
        try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("6:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .transcript, .shown = version("6:a:b") } }});
        if (unseen) {
            try walk.send(.{ .adopted = true }, &.{ .announce, .export_checkpoint });
        } else try walk.send(.{ .adopted = true }, &.{ .announce, .{ .send_message = 7 }, .export_checkpoint });
    }
}

test "a conversation found where a new session was to be made is read first" {
    var walk: Walk = .{};
    try walk.send(.viewed, &.{.look});
    try walk.send(.{ .observed = .{ .present = .{} } }, &.{});
    try walk.send(.{ .open = 7 }, &.{.{ .prepare_open = .{} }});
    try walk.send(.{ .open_planned = .{ .open = .init(.fresh, false) } }, &.{.{ .open_session = .{ .way = .fresh, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .refused }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .done }, &.{.read});
}

test "taking over ends in an open session, or in a withdrawn request" {
    const Case = struct { observation: facts.Observation, refusal: ?facts.Refusal };
    var reply = seen(other);
    reply.present.reply = .{ .id = request_id, .reason = .host_queue };
    for ([_]Case{
        .{ .observation = reply, .refusal = .host_queue },
        .{ .observation = seen(busyWith(.run)), .refusal = .run },
        .{ .observation = seen(busyWith(.awaiting_user)), .refusal = .awaiting_user },
        .{ .observation = .{ .present = .{ .hint = test_hint, .request = .{ .id = @splat('f') } } }, .refusal = .request_pending },
        .{ .observation = .deleted, .refusal = null },
        .{ .observation = tooLarge(null), .refusal = null },
        .{ .observation = .{ .root = .unavailable }, .refusal = null },
    }) |case| {
        var walk = try Walk.requesting();
        try walk.send(.{ .observed = case.observation }, &.{.{ .withdraw_request = request_id }});
        try testing.expectEqualDeep(if (case.refusal) |reason| Takeover{ .refused = reason } else .none, walk.state.viewer.takeover);
    }

    // Somebody else's reply, and one that is letting go: go on waiting.
    var walk = try Walk.requesting();
    reply.present.reply.?.id = @splat('f');
    try walk.send(.{ .observed = reply }, &.{});
    var yielding = other;
    yielding.phase = .yielding;
    try walk.send(.{ .observed = seen(yielding) }, &.{});
    try walk.expect(.requesting);
    try walk.send(.{ .observed = seen(null) }, &.{.{ .prepare_open = .{} }});

    // The process that held it died: the same.
    walk = try Walk.requesting();
    try walk.send(.{ .observed = .{ .present = .{ .hint = test_hint, .request = .{ .id = request_id, .mine = true } } } }, &.{.{ .prepare_open = .{} }});

    // Let go, and not opened after all: nobody else gets it before the request
    // is taken back.
    for ([_]bool{ false, true }) |quits| {
        walk = try Walk.requesting();
        try walk.send(.{ .observed = seen(null) }, &.{.{ .prepare_open = .{} }});
        try testing.expectEqual(request_id, requestOf(&walk.state).?);
        try walk.send(.{ .open_planned = .{ .open = .init(.transcript, true) } }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
        if (quits) try walk.send(.quit, &.{});
        try walk.send(.{ .open_answered = .failed }, if (quits) &.{.{ .withdraw_request = request_id }} else &.{ .{ .withdraw_request = request_id }, .look });
        try testing.expectEqual(null, requestOf(&walk.state));
        try testing.expectEqual(quits, walk.state == .closed);
    }

    // The user, or leaving the Task.
    walk = try Walk.requesting();
    try walk.send(.takeover_cancelled, &.{ .{ .withdraw_request = request_id }, .look });
    try walk.send(.{ .observed = seen(null) }, &.{});
    try testing.expectEqual(Notice.already_free, walk.state.viewer.notice);
    walk = try Walk.requesting();
    try walk.send(.unviewed, &.{.{ .withdraw_request = request_id }});
    try walk.expect(.closed);
    walk = try Walk.requesting();
    try walk.send(.quit, &.{.{ .withdraw_request = request_id }});
    try walk.expect(.closed);
}

test "a holder that does not answer is asked for ten seconds and one last look" {
    var walk = try Walk.requesting();
    walk.now_ms += takeover_wait_ms - 1;
    try walk.send(.tick, &.{});
    walk.now_ms += 1;
    try walk.send(.tick, &.{.look});
    try walk.send(.tick, &.{});
    try walk.send(.{ .observed = seen(other) }, &.{.{ .withdraw_request = request_id }});
    try testing.expectEqualDeep(Takeover{ .refused = .no_response }, walk.state.viewer.takeover);
    try testing.expectEqual(true, controlsOf(walk.state, walk.now_ms).take_over.?);

    // The last look finds it free.
    walk = try Walk.requesting();
    walk.now_ms += takeover_wait_ms;
    try walk.send(.tick, &.{.look});
    try walk.send(.{ .observed = seen(null) }, &.{.{ .prepare_open = .{} }});

    // The last look never comes back.
    walk = try Walk.requesting();
    walk.now_ms += takeover_wait_ms;
    try walk.send(.tick, &.{.look});
    walk.now_ms += last_look_ms;
    try walk.send(.tick, &.{.{ .withdraw_request = request_id }});
}

test "scheduled prompts of the holder are asked about before anything is requested" {
    var looping = other;
    looping.wakeups = 2;
    var walk = try Walk.free();
    try walk.send(.{ .observed = seen(looping) }, &.{});
    try walk.send(.takeover_pressed, &.{});
    try testing.expectEqualDeep(Takeover{ .confirming = 2 }, walk.state.viewer.takeover);
    try walk.send(.takeover_cancelled, &.{});
    try walk.expect(.held_idle);
    try walk.send(.takeover_pressed, &.{});
    try walk.send(.takeover_confirmed, &.{.write_request});
    // Cancelled before the request was written.
    try walk.send(.takeover_cancelled, &.{});
    try walk.send(.{ .takeover_answered = .{ .requested = request_id } }, &.{ .{ .withdraw_request = request_id }, .look });
    try walk.expect(.held_idle);
}

test "a holder that has gone is not in the way of the opening it was asked for" {
    var walk = try Walk.free();
    try walk.send(.{ .observed = seen(other) }, &.{});
    try walk.send(.takeover_pressed, &.{.write_request});
    try walk.send(.{ .takeover_answered = .free }, &.{.{ .prepare_open = .{} }});
    // The opening is planned from this: nobody has it.
    try testing.expectEqual(null, observationOf(&walk.state.viewer, true).present.holder);
    try walk.send(.{ .open_planned = .{ .open = .init(.checkpoint, true) } }, &.{.{ .open_session = .{ .way = .checkpoint, .after_ms = 0 } }});
    // Somebody else came first: AgentCore says so, and nothing is taken over.
    var refused = walk;
    try refused.send(.{ .open_answered = .in_use }, &.{.look});
    try testing.expect(refused.state.viewer.opening == null);
    try refused.send(.{ .observed = seen(other) }, &.{});
    try refused.expect(.held_idle);
    try testing.expect(controlsOf(refused.state, refused.now_ms).take_over.?);
    // Nobody did.
    try walk.send(.{ .open_answered = .done }, &.{.{ .confirm_synced = version("4:a:b") }});
    try walk.expect(.syncing);

    // Taken back before the answer: it says that the way is free.
    walk = try Walk.free();
    try walk.send(.{ .observed = seen(other) }, &.{});
    try walk.send(.takeover_pressed, &.{.write_request});
    try walk.send(.takeover_cancelled, &.{});
    try walk.send(.{ .takeover_answered = .free }, &.{.look});
    try walk.expect(.free);
    try walk.send(.{ .observed = seen(null) }, &.{});
    try testing.expectEqual(Notice.already_free, walk.state.viewer.notice);
}

test "a holder is asked once, however often it is pressed" {
    var walk = try Walk.free();
    try walk.send(.{ .observed = seen(other) }, &.{});
    try walk.send(.takeover_pressed, &.{.write_request});
    try walk.send(.takeover_pressed, &.{});
    try walk.send(.{ .takeover_answered = .{ .requested = request_id } }, &.{});
    try walk.send(.takeover_pressed, &.{});
    try walk.send(.{ .observed = seen(other) }, &.{});
    try walk.send(.takeover_pressed, &.{});
    try walk.expect(.requesting);

    // So is one whose scheduled prompts end.
    var looping = other;
    looping.wakeups = 2;
    walk = try Walk.free();
    try walk.send(.{ .observed = seen(looping) }, &.{});
    try walk.send(.takeover_pressed, &.{});
    try walk.send(.takeover_pressed, &.{});
    try walk.send(.takeover_confirmed, &.{.write_request});
    try walk.send(.takeover_confirmed, &.{});
}

test "taking over sends nothing by itself" {
    var walk = try Walk.requesting();
    try walk.send(.{ .observed = seen(null) }, &.{.{ .prepare_open = .{} }});
    try walk.send(.{ .open_planned = .{ .open = .init(.transcript, true) } }, &.{.{ .open_session = .{ .way = .transcript, .after_ms = 0 } }});
    try walk.send(.{ .open_answered = .done }, &.{.{ .confirm_synced = version("4:a:b") }});
    try walk.send(.{ .confirm_answered = .{ .synced = .{ .content_id = version("4:a:b"), .wrote = .none } } }, &.{.{ .adopt = .{ .way = .transcript, .shown = version("4:a:b") } }});
    try walk.send(.{ .adopted = true }, &.{ .announce, .export_checkpoint });
}

test "an idle Session is given to who asks, a busy one is not" {
    const asked: facts.Request = .{ .id = request_id, .product = metacodes };
    var walk = try Walk.idle();
    try walk.send(.{ .requested = asked }, &.{.{ .prepare_yield = request_id }});
    try walk.expect(.yielding);
    try testing.expectEqual(Controls{}, controlsOf(walk.state, walk.now_ms));
    try walk.send(.{ .open = 7 }, &.{.{ .return_message = .{ .id = 7, .to = .resend } }});
    try walk.send(.{ .yield_answered = .{ .ready = .{ .content_id = version("8:a:b"), .wakeups = 1, .hint = test_hint } } }, &.{ .{ .note_wakeups_ended = 1 }, .{ .close_session = version("8:a:b") } });
    try walk.send(.released, &.{.look});
    try walk.expect(.handing_over);
    // It was not taken: writing is possible here again, at once.
    try walk.send(.{ .observed = seen(null) }, &.{});
    try testing.expectEqual(Notice.not_taken_over, walk.state.viewer.notice);
    try testing.expect(controlsOf(walk.state, walk.now_ms).send);

    const Case = struct { busy: Busy, expected: []const Action };
    for ([_]Case{
        .{ .busy = .host_queue, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_queue } }} },
        .{ .busy = .host_busy, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_busy } }} },
        .{ .busy = .share_copy_unsaved, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_busy } }} },
        // AgentCore answers for a turn it is at. One it was asked about has
        // not begun there, or has ended.
        .{ .busy = .run, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_queue } }} },
        .{ .busy = .compact, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_queue } }} },
        .{ .busy = .background_job, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_busy } }} },
        .{ .busy = .awaiting_user, .expected = &.{.{ .decline = .{ .id = request_id, .reason = .host_busy } }} },
    }) |case| {
        walk = try Walk.idle();
        try walk.send(.{ .activity = case.busy }, &.{});
        try walk.send(.{ .requested = asked }, case.expected);
        try walk.expect(.busy);
    }
}

test "leaving the screen while writing closes after release, and a late look cannot reopen it" {
    const asked: facts.Request = .{ .id = request_id, .product = metacodes };
    var walk = try Walk.idle();
    try walk.send(.unviewed, &.{});
    try walk.expect(.idle);
    try walk.send(.{ .requested = asked }, &.{.{ .prepare_yield = request_id }});
    try walk.send(.unviewed, &.{});
    try walk.expect(.yielding);
    try walk.send(.{ .yield_answered = .{ .ready = .{ .content_id = version("8:a:b") } } }, &.{.{ .close_session = version("8:a:b") }});
    try walk.send(.released, &.{.look});
    try walk.expect(.handing_over);
    try walk.send(.unviewed, &.{});
    try walk.expect(.closed);
    try walk.send(.{ .observed = seen(other) }, &.{});
    try walk.expect(.closed);
    try walk.send(.viewed, &.{.look});
    try walk.expect(.unavailable);
    try walk.send(.{ .observed = seen(other) }, &.{.read});
    try walk.expect(.held_idle);
    try walk.send(.takeover_pressed, &.{.write_request});
    try testing.expect(walk.state.viewer.takeover == .asking);

    var lost = try Walk.idle();
    try lost.send(.execution_lost, &.{.look});
    try lost.expect(.unavailable);
    try lost.send(.unviewed, &.{});
    try lost.expect(.closed);
}

test "an opening or an unanswered takeover keeps its viewer after leaving the screen" {
    var opening_case = try Walk.free();
    try opening_case.send(.{ .open = null }, &.{.{ .prepare_open = .{} }});
    try opening_case.send(.unviewed, &.{});
    try testing.expect(opening_case.state == .viewer);
    try testing.expect(opening_case.state.viewer.opening != null);

    var takeover = try Walk.free();
    try takeover.send(.{ .observed = seen(other) }, &.{});
    try takeover.send(.takeover_pressed, &.{.write_request});
    try takeover.send(.unviewed, &.{});
    try testing.expect(takeover.state == .viewer);
    try testing.expect(takeover.state.viewer.takeover == .asking);
    try testing.expect(takeover.state.viewer.takeover.asking.cancelled);
    try takeover.send(.{ .takeover_answered = .{ .refused = .failed } }, &.{.look});
    try testing.expect(takeover.state.viewer.takeover == .none);
    try takeover.send(.unviewed, &.{});
    try testing.expect(takeover.state == .closed);

    try opening_case.send(.execution_lost, &.{.look});
    try testing.expect(opening_case.state.viewer.opening == null);
    try opening_case.send(.unviewed, &.{});
    try testing.expect(opening_case.state == .closed);
}

test "a yield that is not ready goes back to where it came from" {
    const Case = struct { reason: @FieldType(YieldAnswer, "refused"), code: Code };
    for ([_]Case{
        .{ .reason = .retry_later, .code = .idle },
        .{ .reason = .request_cancelled, .code = .idle },
        .{ .reason = .run, .code = .busy },
        .{ .reason = .compact, .code = .busy },
        .{ .reason = .awaiting_user, .code = .busy },
        .{ .reason = .background_job, .code = .busy },
        .{ .reason = .share_copy_unsaved, .code = .busy },
    }) |case| {
        var walk = try Walk.idle();
        try walk.send(.{ .let_go = .capacity }, &.{.{ .prepare_yield = null }});
        try walk.send(.{ .yield_answered = .{ .refused = case.reason } }, &.{});
        try walk.expect(case.code);
    }
    var walk = try Walk.idle();
    try walk.send(.{ .let_go = .capacity }, &.{.{ .prepare_yield = null }});
    try walk.send(.{ .yield_answered = .{ .ready = .{ .content_id = version("8:a:b") } } }, &.{.{ .close_session = version("8:a:b") }});
    try walk.send(.{ .release_failed = .{ .usable = true } }, &.{.abort_yield});
    try walk.expect(.idle);
}

test "one let go because it got too large asks to go on alone, and one somebody asked for does not" {
    const asked: facts.Request = .{ .id = request_id, .product = metacodes };
    const let_go = version("50331648:a:b");
    const Case = struct { event: Event, request: ?RequestId = null, expected: []const Action, code: Code = .free };
    for ([_]Case{
        .{ .event = .{ .let_go = .large_copy }, .expected = &.{ .{ .leave_sharing = let_go }, .look } },
        .{ .event = .{ .requested = asked }, .request = request_id, .expected = &.{.look}, .code = .handing_over },
        .{ .event = .{ .let_go = .capacity }, .expected = &.{.look} },
        .{ .event = .{ .let_go = .model_change }, .expected = &.{.look} },
        .{ .event = .{ .let_go = .archive }, .expected = &.{.look} },
    }) |case| {
        errdefer std.debug.print("{any}\n", .{case.event});
        var walk = try Walk.idle();
        try walk.send(case.event, &.{.{ .prepare_yield = case.request }});
        try walk.send(.{ .yield_answered = .{ .ready = .{ .content_id = let_go, .hint = test_hint } } }, &.{.{ .close_session = let_go }});
        try walk.send(.released, case.expected);
        try walk.expect(case.code);
    }
    // AgentCore keeps it: nothing changes.
    var walk = try Walk.idle();
    try walk.send(.{ .let_go = .large_copy }, &.{.{ .prepare_yield = null }});
    try walk.send(.{ .yield_answered = .{ .refused = .background_job } }, &.{});
    try walk.expect(.busy);
    // Quitting goes before it.
    walk = try Walk.idle();
    try walk.send(.{ .let_go = .large_copy }, &.{.{ .prepare_yield = null }});
    try walk.send(.quit, &.{});
    try walk.send(.{ .yield_answered = .{ .ready = .{ .content_id = let_go } } }, &.{.{ .close_session = let_go }});
    try walk.send(.released, &.{});
    try walk.expect(.closed);
}

test "two idle minutes let the session go, and retry_later does not start them over" {
    var walk = try Walk.idle();
    walk.now_ms += idle_release_ms - 1;
    try walk.send(.tick, &.{});
    try walk.send(.{ .activity = .run }, &.{});
    try walk.send(.{ .activity = null }, &.{});
    walk.now_ms += idle_release_ms - 1;
    try walk.send(.tick, &.{});
    walk.now_ms += 1;
    try walk.send(.tick, &.{.{ .prepare_yield = null }});
    try walk.send(.{ .yield_answered = .{ .refused = .retry_later } }, &.{});
    walk.now_ms += 1_000;
    try walk.send(.tick, &.{.{ .prepare_yield = null }});
    try walk.send(.{ .yield_answered = .{ .ready = .{ .content_id = version("4:a:b"), .hint = test_hint } } }, &.{.{ .close_session = version("4:a:b") }});
    try walk.send(.released, &.{.look});
    try walk.expect(.free);
    try testing.expect(controlsOf(walk.state, walk.now_ms).send);
}

test "quitting never waits for the shared copy" {
    var walk = try Walk.idle();
    try walk.send(.quit, &.{.{ .prepare_yield = null }});
    try walk.send(.{ .yield_answered = .{ .refused = .share_copy_unsaved } }, &.{ .note_unsaved, .{ .close_session = null } });
    try walk.send(.released, &.{});
    try walk.expect(.closed);

    walk = try Walk.idle();
    try walk.send(.quit, &.{.{ .prepare_yield = null }});
    for (0..quit_retries) |_| {
        try walk.send(.{ .yield_answered = .{ .refused = .retry_later } }, &.{});
        try walk.send(.tick, &.{.{ .prepare_yield = null }});
        try walk.send(.tick, &.{});
    }
    try walk.send(.{ .yield_answered = .{ .refused = .retry_later } }, &.{.{ .close_session = null }});
}

test "losing the execution process makes a viewer of every Task" {
    const lost = &[_]Action{.look};
    var walk = try Walk.idle();
    try walk.send(.execution_lost, lost);
    try walk.expect(.unavailable);
    walk = try Walk.syncing(7);
    try walk.send(.execution_lost, &.{ .{ .return_message = .{ .id = 7, .to = .resend } }, .look });
    walk = try Walk.requesting();
    try walk.send(.execution_lost, lost);
    try testing.expectEqual(Takeover.none, walk.state.viewer.takeover);
}

test "whatever happens, a message is answered once and no state is skipped" {
    var prng: std.Random.DefaultPrng = .init(0x5e55);
    const random = prng.random();
    for (0..2_000) |_| {
        var state: State = .closed;
        var now_ms: i64 = 0;
        var given: MessageId = 0;
        var answered: std.AutoHashMapUnmanaged(MessageId, void) = .empty;
        defer answered.deinit(testing.allocator);
        for (0..200) |turn| {
            now_ms += random.intRangeAtMost(i64, 0, 4_000);
            const event = if (turn < 190) randomEvent(random, &given) else switch (turn % 3) {
                0 => Event.quit,
                1 => Event{ .open_answered = .failed },
                else => Event.released,
            };
            const before = codeOf(state);
            const requested = state == .viewer and state.viewer.takeover == .requesting;
            const elsewhere = state == .writer and state.writer == .syncing and state.writer.syncing.changed_elsewhere;
            const actions = step(&state, event, now_ms);
            var withdrew = false;
            for (actions.slice()) |action| {
                const id = switch (action) {
                    .send_message => |id| id,
                    .return_message => |message| message.id,
                    .stop_sharing => |id| id orelse continue,
                    .withdraw_request => {
                        withdrew = true;
                        continue;
                    },
                    else => continue,
                };
                if (action == .send_message) try testing.expect(!elsewhere);
                try testing.expect(!(try answered.getOrPut(testing.allocator, id)).found_existing);
            }
            const after = codeOf(state);
            // A Session is confirmed before it can be written to.
            if (state == .writer and before != after) switch (after) {
                .idle => try testing.expect(before == .busy or before == .yielding),
                .busy => try testing.expect(before == .idle or before == .yielding or (before == .syncing and event == .adopted)),
                .yielding => try testing.expect(before == .idle or (before == .busy and event == .quit)),
                else => {},
            };
            if (requested and after != .requesting and event != .execution_lost)
                try testing.expect(withdrew or (state == .viewer and state.viewer.opening != null));
        }
        // Everything that was started has ended by now.
        try testing.expectEqual(given, answered.count());
    }
}

fn randomEvent(random: std.Random, given: *MessageId) Event {
    const versions = [_][]const u8{ "none", "4:a:b", "6:a:b" };
    const id = version(versions[random.uintLessThan(usize, versions.len)]);
    const answers = std.enums.values(Answer);
    const answer = if (random.boolean()) .done else answers[random.uintLessThan(usize, answers.len)];
    var holder = other;
    holder.wakeups = random.uintLessThan(u32, 2);
    return switch (random.uintLessThan(u8, 32)) {
        0 => .viewed,
        1 => .unviewed,
        2, 3, 4 => .{ .observed = seen(null) },
        5, 6 => .{ .observed = seen(holder) },
        7 => .{ .observed = seen(busyWith(.run)) },
        8 => .{ .observed = if (random.boolean()) .deleted else .{ .root = .unavailable } },
        9, 10, 11 => .{ .read = .{ .shown = id, .hint = test_hint, .unseen = random.boolean() } },
        12 => .read_failed,
        13 => .tick,
        14 => .takeover_pressed,
        15 => if (random.boolean()) .takeover_confirmed else .takeover_cancelled,
        16 => .{ .takeover_answered = switch (random.uintLessThan(u8, 3)) {
            0 => .free,
            1 => .{ .requested = request_id },
            else => .{ .refused = .run },
        } },
        17, 18 => message: {
            if (random.uintLessThan(u8, 4) == 0) break :message .{ .open = null };
            given.* += 1;
            break :message .{ .open = given.* };
        },
        19, 20 => .{ .open_planned = .{ .open = .init(std.enums.values(opening.Way)[random.uintLessThan(usize, 3)], random.boolean()) } },
        21, 22 => .{ .open_answered = answer },
        23, 24 => .{ .confirm_answered = .{ .synced = .{ .content_id = id, .wrote = std.enums.values(Wrote)[random.uintLessThan(usize, 4)] } } },
        25 => .{ .confirm_answered = if (random.boolean()) .changed_elsewhere else .{ .failed = .io_failed } },
        26 => .{ .adopted = random.uintLessThan(u8, 4) != 0 },
        27 => .{ .activity = if (random.boolean()) null else .host_queue },
        28 => .{ .requested = .{ .id = request_id } },
        29 => .{ .yield_answered = if (random.boolean()) .{ .ready = .{ .content_id = id } } else .{ .refused = .retry_later } },
        30 => .released,
        else => if (random.uintLessThan(u8, 8) == 0) .execution_lost else .{ .let_go = .capacity },
    };
}

test "messages come back before what was typed since, whole" {
    const allocator = testing.allocator;
    const Case = struct { returned: []const []const u8, draft: []const u8, expected: []const u8 };
    for ([_]Case{
        .{ .returned = &.{"改成 43\n"}, .draft = "", .expected = "改成 43\n" },
        .{ .returned = &.{"first"}, .draft = " then ", .expected = "first\n\n then " },
        .{ .returned = &.{ "first", "second" }, .draft = "third", .expected = "first\n\nsecond\n\nthird" },
        .{ .returned = &.{}, .draft = "kept", .expected = "kept" },
    }) |case| {
        const text = try restoredDraft(allocator, case.returned, case.draft);
        defer allocator.free(text);
        try testing.expectEqualStrings(case.expected, text);
    }
}
