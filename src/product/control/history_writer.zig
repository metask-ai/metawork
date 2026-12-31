//! Product Control's history writer (docs/product-architecture.md
//! §4.1). The owner of a fact decides what is written and how strictly; the
//! writer decides when a write may start, merges ordinary writes, orders
//! confirmed writes before projections, and handles a write whose outcome is
//! unknown. It is a component of Control, not an aggregate: Task history and
//! Workspace registration share one store.
//!
//! A write whose outcome is unknown is never written over and never read
//! back on the main thread while the approval lane runs. The writer reads it
//! back on that lane, one readback at a time, whatever kind of write it was:
//! a best-effort or required commit, a handoff, a model selection, an
//! approval mode change or a restore's binding. A readback that stays
//! unknown waits 1 s, then twice as long each time up to 60 s, before the
//! next; the user's "recover history" may try again at once. Until a
//! readback decides, everything the unknown write froze stays frozen: no
//! write is retried, no candidate dropped, no outcome guessed. A readback
//! that finds the write did not land leaves the store `write_failed`, so
//! the lane never loops write, readback, write on its own. Shutdown, after
//! the lane is joined, reads an ordinary write back once on the main thread
//! before its last commit.
//!
//! The writer's background work runs on the approval lane, whose slots are
//! Task's. Control's approval pass reaps the lane and hands the writer what is
//! its own (`finishProjection`, `noteLaneHealth`); a confirmed write Task asks
//! for is captured here (`captureApproval`, `captureRecoveryBinding`) and
//! queued by Task. Nothing of Task's reaches the writer through a callback.

const std = @import("std");
const product_log = @import("metawork_log_contract");
const control_runtime = @import("runtime.zig");
const Runtime = control_runtime.Runtime;
const Error = control_runtime.Error;
const PersistenceRecoveryOutcome = control_runtime.PersistenceRecoveryOutcome;
const HandoffTransaction = control_runtime.HandoffTransaction;
const product_task = @import("metawork_product_task");
const task_persistence = product_task.history;
const task_runtime = product_task;
const TaskPersistenceHealth = task_persistence.Health;
const CheckpointPersistenceOverride = task_persistence.CheckpointPersistenceOverride;

/// When the next `task.history_commit_slow` may be recorded, and how many
/// slow commits went unrecorded since the last one.
pub const SlowHistoryCommits = struct {
    /// Longer than one 60 Hz frame on the main thread.
    pub const threshold_ms: u64 = 16;
    pub const interval_ms: u64 = std.time.ms_per_hour;
    next_record_ms: ?u64 = null,
    suppressed: u64 = 0,
};

pub const HistoryWritePurpose = enum {
    projection,
    required,
    checkpoint,

    fn writeKind(self: HistoryWritePurpose) WriteKind {
        return switch (self) {
            .projection => .projection,
            .required => .required,
            .checkpoint => .checkpoint,
        };
    }
};

/// A one-shot monotonic timer for the writer's readback backoff. The writer
/// asks for it and Application runs it, then calls
/// `Runtime.onHistoryReadbackTimer`: the same shape as MCP's refresh timer.
pub const ReadbackTimer = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    arm_after: *const fn (?*anyopaque, u64) bool = noArm,
    cancel: *const fn (?*anyopaque) void = noCancel,

    fn noArm(_: ?*anyopaque, _: u64) bool {
        return false;
    }

    fn noCancel(_: ?*anyopaque) void {}
};

/// What is about to be written, for `Writer.gate`.
pub const WriteKind = enum {
    /// A best-effort commit on the main thread, after a command or a change
    /// a lifecycle pass found.
    projection,
    /// A commit its caller must see land: a Schedule occurrence, a deletion.
    required,
    /// An Inbox handoff's confirmed commit.
    handoff,
    /// A model selection's confirmed commit.
    model_intent,
    /// A restore's binding, confirmed on the approval lane.
    recovery_binding,
    /// The writer's own best-effort commit on the approval lane.
    background_projection,
    /// A Run's or a compaction's exported checkpoint, on the main thread. It
    /// waits for a write that is under way and for nothing else.
    checkpoint,
    /// A Session detach that exports a checkpoint first.
    checkpoint_detach,
};

/// Whether a write of one kind may start now. The one place every writer
/// question is answered; its callers only map the answer to their errors.
pub const Gate = enum {
    open,
    /// No history store is configured: nothing to write.
    not_configured,
    /// The writer, or a transaction that owns it, is busy.
    busy,
    /// An earlier write's outcome is unknown and must be read back first.
    outcome_unknown,
    /// The store does not take this kind of write in its current health.
    unavailable,
};

pub const Writer = struct {
    /// The store's health as the writer last learned it; Control projects it.
    health: TaskPersistenceHealth = .unavailable,
    /// A durable change no commit has covered yet.
    dirty: bool = false,
    /// A durable Agent event boundary the current drain pass applied that no
    /// whole-history commit has covered yet. The pass commits once before it
    /// returns, however many boundaries it crossed.
    event_pending: bool = false,
    /// The main thread's write whose outcome is unknown.
    ordinary_unknown: ?task_persistence.CommitToken = null,
    /// The approval lane's write for the writer, or a model selection's
    /// confirmed write, whose outcome is unknown. It keeps its exact
    /// candidate until a readback decides the canonical record.
    background_unknown: ?task_persistence.CommitToken = null,
    /// An Inbox handoff whose confirmed commit is `ordinary_unknown`.
    pending_handoff: ?HandoffTransaction = null,
    slow_commits: SlowHistoryCommits = .{},
    timer: ReadbackTimer = .{},
    /// Whether `timer` is armed.
    timer_armed: bool = false,
    /// The readback on the approval lane, and whose unknown write it reads.
    readback: ?Readback = null,
    /// How long the readback after one that stayed unknown waits; 0 before
    /// the first such readback.
    readback_backoff_ms: u64 = 0,
    /// When, on the run clock, the next readback is due; null when it is due
    /// now. Without a run clock only the timer or the user makes it due.
    readback_due_ms: ?u64 = null,

    const Readback = enum {
        /// `ordinary_unknown`, and the handoff that waits on it.
        ordinary,
        /// `background_unknown`.
        background,
        /// An approval mode change's or a restore binding's write; its token
        /// is Task's.
        adoption,
    };
    pub const first_backoff_ms: u64 = std.time.ms_per_s;
    pub const max_backoff_ms: u64 = std.time.ms_per_min;

    fn control(self: *Writer) *Runtime {
        return @alignCast(@fieldParentPtr("history_writer", self));
    }

    fn controlConst(self: *const Writer) *const Runtime {
        return @alignCast(@fieldParentPtr("history_writer", self));
    }

    /// Whether the start could not take the history on disk. That stays so
    /// until a recovery replaces it: nothing is written before.
    pub fn untaken(self: *const Writer) bool {
        return self.health == .read_failed or self.health == .corrupt;
    }

    /// Whether no write may start: an unknown outcome is outstanding, or a
    /// transaction on the approval lane owns the store.
    pub fn blocked(self: *const Writer) bool {
        return self.ordinary_unknown != null or self.backgroundBlocked();
    }

    fn backgroundBlocked(self: *const Writer) bool {
        return self.background_unknown != null or self.controlConst().task_runtime.approvalHistoryBlocked();
    }

    pub fn gate(self: *Writer, kind: WriteKind) Gate {
        const c = self.control();
        const configured = c.task_persistence.enabled or c.task_persistence.restore_failed;
        const unconfigured = self.health == .unavailable and !configured;
        return switch (kind) {
            .projection => if (self.ordinaryPending())
                .outcome_unknown
            else if (self.blocked())
                .busy
            else if (c.task_runtime.approvalChangePending() and !c.executor_shutdown)
                // The lane has it. Once that is joined there is no later write
                // to leave it to: the last one goes ahead, with the mode that
                // was committed.
                .busy
            else
                .open,
            .required => if (self.requiredBlocked())
                .busy
            else
                .open,
            .handoff => if (!c.task_persistence.enabled or self.health == .degraded or
                !self.health.allowsWrite(.after_readback))
                .unavailable
            else if (self.ordinaryPending())
                .outcome_unknown
            else if (self.requiredBlocked() or c.task_runtime.approvalChangePending())
                .busy
            else
                .open,
            .model_intent => if (self.blocked())
                .busy
            else if (!configured)
                .not_configured
            else if (!self.health.allowsWrite(.retry_failed))
                .unavailable
            else
                .open,
            .recovery_binding => if (unconfigured)
                .not_configured
            else if (!self.health.operational())
                .unavailable
            else if (self.blocked())
                .busy
            else
                .open,
            .background_projection => if (!self.dirty or c.shutting_down or
                !self.health.operational() or self.blocked())
                .busy
            else
                .open,
            // A pending approval change is no reason to wait: it may itself
            // wait for the lease this checkpoint holds. What an unknown
            // outcome freezes ends with no write, so it is not busy either.
            .checkpoint => if (self.ordinaryPending())
                .outcome_unknown
            else if (self.background_unknown != null or c.task_runtime.approvalHistoryUnknown())
                .unavailable
            else if (c.task_runtime.approvalHistoryBlocked())
                .busy
            else
                .open,
            .checkpoint_detach => if (self.health.operational()) .open else .unavailable,
        };
    }

    /// When a model selection may be written, for one that would wait. The
    /// writes in the way are those `blocked` names: one under way ends by
    /// itself, one whose outcome is unknown may not.
    pub fn modelIntentTurn(self: *const Writer) enum { now, after_write, selection_unknown, unknown } {
        if (!self.blocked()) return .now;
        const tasks = &self.controlConst().task_runtime;
        if (tasks.modelIntentPending()) return .selection_unknown;
        if (self.ordinary_unknown != null or self.background_unknown != null or tasks.approvalHistoryUnknown()) return .unknown;
        return .after_write;
    }

    /// An ordinary write, or a handoff that waits on it, has no known outcome.
    fn ordinaryPending(self: *const Writer) bool {
        return self.ordinary_unknown != null or self.pending_handoff != null;
    }

    /// Whether what a command leaves to be written gets there by itself: now, or
    /// once the write or the readback under way is over, however many that
    /// takes. Not while the store takes no write.
    pub fn willWrite(self: *const Writer) bool {
        return self.controlConst().task_persistence.enabled and self.health.allowsWrite(.after_readback);
    }

    /// Whether a required commit must wait. Required commits get every wake
    /// before an opportunistic projection.
    pub fn requiredBlocked(self: *const Writer) bool {
        return self.backgroundBlocked() or self.ordinaryPending();
    }

    /// When a required commit may be made, for one that would wait. A write
    /// under way ends by itself, one whose outcome is unknown may not.
    pub fn requiredTurn(self: *const Writer) enum { now, after_write, unknown } {
        if (!self.requiredBlocked()) return .now;
        return if (self.outcomeUnknown()) .unknown else .after_write;
    }

    /// Whether nobody can tell yet if a write reached the store. No message
    /// begins a Run before that is known.
    pub fn outcomeUnknown(self: *const Writer) bool {
        return self.ordinaryPending() or self.background_unknown != null or
            self.controlConst().task_runtime.approvalHistoryUnknown();
    }

    /// The readback of `ordinary_unknown` decided: the write landed or it did
    /// not. A handoff that waited on it ends now; otherwise what memory has
    /// that the store may not is written again. A write the readback proves
    /// did not land leaves the store `write_failed` (PA:730): the writer's
    /// own lane stops writing, and the next write is a command's or the
    /// user's "recover history", as before the writer.
    fn settleOrdinary(self: *Writer, committed: bool) void {
        const c = self.control();
        self.ordinary_unknown = null;
        if (self.pending_handoff) |*transaction| {
            if (transaction.created) |*created| created.task.reveal();
            c.finishHandoff(transaction, committed);
            self.pending_handoff = null;
        } else {
            self.dirty = true;
        }
        self.setHealth(if (committed) .ready else .write_failed, .unknown);
        c.bumpRevision();
    }

    /// Which unknown write the next readback reads; null when none waits.
    fn readbackTarget(self: *const Writer) ?Readback {
        if (self.ordinary_unknown != null) return .ordinary;
        if (self.background_unknown != null) return .background;
        if (self.controlConst().task_runtime.approvalHistoryBlocked()) return .adoption;
        return null;
    }

    /// Hands one readback to the approval lane, whatever its backoff says.
    fn startReadback(self: *Writer, target: Readback) !void {
        const c = self.control();
        if (c.task_runtime.approvalHistoryWorkerActive()) return error.TaskBusy;
        switch (target) {
            .ordinary, .background => {
                if (!c.task_runtime.approvalJobCapacityAvailable()) return error.QueueFull;
                c.syncHistoryCredentials(&.{}, null);
                const token = if (target == .ordinary) self.ordinary_unknown.? else self.background_unknown.?;
                var input: task_runtime.HistoryInput = .{ .resolution = token };
                errdefer input.deinit();
                try c.task_runtime.queueApprovalProjection(input, c.task_persistence, c.approvalExecutor(), c.approvalNotifier());
            },
            .adoption => try c.task_runtime.queueTaskHistoryReadback(c.task_persistence, c.approvalExecutor(), c.approvalNotifier()),
        }
        self.readback = target;
    }

    /// One readback stayed unknown: the next one waits, longer each time.
    fn backOff(self: *Writer) void {
        const c = self.control();
        self.readback_backoff_ms = if (self.readback_backoff_ms == 0)
            first_backoff_ms
        else
            @min(self.readback_backoff_ms *| 2, max_backoff_ms);
        self.readback_due_ms = if (c.run_clock.now()) |now| now +| self.readback_backoff_ms else std.math.maxInt(u64);
        self.cancelTimer();
        if (self.timer.enabled and !c.shutting_down)
            self.timer_armed = self.timer.arm_after(self.timer.context, self.readback_backoff_ms);
    }

    /// A readback decided: the next unknown write starts without waiting.
    fn resetBackoff(self: *Writer) void {
        self.readback_backoff_ms = 0;
        self.readback_due_ms = null;
        self.cancelTimer();
    }

    fn readbackDue(self: *const Writer) bool {
        const due = self.readback_due_ms orelse return true;
        const now = self.controlConst().run_clock.now() orelse return false;
        return now >= due;
    }

    /// Starts the readback an unknown write waits for, once its backoff has
    /// passed. A backoff belongs to the unknown write it waits for: with none
    /// left, the next unknown write is read back without waiting.
    fn pumpReadback(self: *Writer) void {
        const c = self.control();
        if (c.shutting_down) return;
        if (c.task_runtime.approvalHistoryWorkerActive()) return;
        const target = self.readbackTarget() orelse return self.resetBackoff();
        if (!self.readbackDue()) return;
        self.startReadback(target) catch |err| switch (err) {
            // Task has no token to read back: the transaction ends its own way.
            error.ApprovalUnavailable => {},
            else => self.backOff(),
        };
    }

    /// Task reaped the readback of its own write, which the writer judges by
    /// whether Task still waits. Runs right after the reap, before any other
    /// history job may start, so an idle lane means this readback is over.
    /// While Task's write is unknown no other confirmed write can start, so a
    /// Task that still waits waits on the same write.
    pub fn noteAdoptionReadback(self: *Writer) void {
        const c = self.control();
        if (self.readback != .adoption or c.task_runtime.approvalHistoryWorkerActive()) return;
        self.readback = null;
        if (self.readbackTarget() != .adoption) return self.resetBackoff();
        if (!c.shutting_down) self.backOff();
    }

    /// Shutdown joined the approval lane, so the last commit cannot wait for
    /// a background readback. An ordinary write's unknown outcome is read
    /// back here, once, on the main thread, as the last commit did before
    /// the writer; with the store recovered, that commit then writes what
    /// changed since. Task's own writes stay frozen for the next launch.
    pub fn readBackAtShutdown(self: *Writer) void {
        const c = self.control();
        std.debug.assert(c.executor_shutdown);
        const token = self.ordinary_unknown orelse return;
        c.syncHistoryCredentials(&.{}, null);
        const outcome = c.task_persistence.resolveCommit(token);
        if (outcome != .outcome_unknown) self.settleOrdinary(outcome == .committed);
    }

    /// Application ran the readback timer out.
    pub fn onTimer(self: *Writer) void {
        self.timer_armed = false;
        self.readback_due_ms = null;
    }

    pub fn cancelTimer(self: *Writer) void {
        if (!self.timer_armed) return;
        self.timer.cancel(self.timer.context);
        self.timer_armed = false;
    }

    /// An owner reported a durable change; the writer commits it with the
    /// next write it makes.
    pub fn noteDurableChange(self: *Writer) void {
        self.dirty = true;
    }

    /// An Agent event the current drain pass applied crossed a durable
    /// boundary.
    pub fn noteEventBoundary(self: *Writer) void {
        self.event_pending = true;
    }

    /// The drain pass is over: one commit covers every boundary it crossed.
    pub fn commitDrainedEvents(self: *Writer) void {
        if (!self.event_pending) return;
        self.event_pending = false;
        self.commitProjection();
    }

    pub fn captureCandidate(self: *Writer, checkpoint: ?CheckpointPersistenceOverride) Error!task_persistence.OwnedCandidate {
        const c = self.control();
        c.syncHistoryCredentials(&.{}, null);
        var scratch = try c.buildTaskStateWireWithCheckpoint(checkpoint);
        defer scratch.deinit();
        if (c.containsKnownHistoryCredential(scratch.state, scratch.preserved)) return error.TaskStoreEncodeFailed;
        return task_persistence.OwnedCandidate.capture(c.allocator, .{ .value = scratch.state, .preserved = scratch.preserved });
    }

    /// Hands the writer's own best-effort commit to the approval lane.
    pub fn queueProjection(self: *Writer) !void {
        const c = self.control();
        if (!c.task_runtime.approvalJobCapacityAvailable()) return error.QueueFull;
        var input: task_runtime.HistoryInput = .{ .candidate = try self.captureCandidate(null) };
        errdefer input.deinit();
        try c.task_runtime.queueApprovalProjection(input, c.task_persistence, c.approvalExecutor(), c.approvalNotifier());
        self.dirty = false;
    }

    /// The approval lane finished the writer's own job: a projection or the
    /// readback of `background_unknown`.
    pub fn finishProjection(self: *Writer, completion: task_runtime.Runtime.ApprovalProjectionCompletion) void {
        const c = self.control();
        if (completion.readback) {
            const target = self.readback orelse .background;
            self.readback = null;
            const decided = if (completion.commit) |result| result != .outcome_unknown else false;
            if (decided) self.resetBackoff() else if (!c.shutting_down) self.backOff();
            if (target == .ordinary) {
                if (decided) self.settleOrdinary(completion.commit.? == .committed);
                return;
            }
        }
        if (completion.commit) |result| switch (result) {
            .committed, .failed => {
                if (completion.readback) {
                    self.background_unknown = null;
                    self.dirty = true;
                }
                // A write proven not to have landed, whether the lane saw it
                // fail or a readback found the old record, leaves the store
                // `write_failed`: the lane does not write again on its own.
                if (result == .committed)
                    self.setHealth(.ready, .unknown)
                else {
                    self.dirty = true;
                    self.markWriteFailed(completion.failure_origin);
                }
            },
            .outcome_unknown => {
                if (!completion.readback) {
                    std.debug.assert(self.background_unknown == null);
                    self.background_unknown = completion.token;
                }
                self.dirty = true;
                self.setHealth(.outcome_unknown, .unknown);
            },
        } else if (!completion.readback) {
            self.dirty = true;
            if (!c.shutting_down) self.markWriteFailed(.unknown);
        }
    }

    /// The readback of a prepared model intent's unknown write ended: Task
    /// settled the intent, and the writer learns what it found. Its backoff
    /// is the adoption readback's (`noteAdoptionReadback`).
    pub fn finishModelIntentReadback(self: *Writer, found: ?task_persistence.Commit, origin: product_log.Origin) void {
        const result = found orelse return;
        self.dirty = true;
        switch (result) {
            .committed => self.setHealth(.ready, .unknown),
            .failed => self.markWriteFailed(origin),
            .outcome_unknown => self.setHealth(.outcome_unknown, .unknown),
        }
    }

    /// What a confirmed write on the approval lane did to the store's health.
    pub fn noteLaneHealth(self: *Writer, health: task_runtime.Runtime.ApprovalHistoryHealth, origin: product_log.Origin) void {
        switch (health) {
            .ready => self.setHealth(.ready, .unknown),
            .write_failed => self.markWriteFailed(origin),
            .outcome_unknown => self.setHealth(.outcome_unknown, .unknown),
        }
    }

    /// During shutdown a restore's binding write whose outcome no readback
    /// decided becomes the writer's to witness on the next launch.
    pub fn takeShutdownWitness(self: *Writer) void {
        const c = self.control();
        if (c.task_runtime.takeShutdownRestoreWitness()) |token| {
            std.debug.assert(self.background_unknown == null);
            self.background_unknown = token;
        }
    }

    /// An approval change's confirmed write (`persist.approval_confirmation`):
    /// what Task's record now says, with the change's candidate checkpoint, for
    /// Task to queue on its approval lane. Task asked only once the writer let
    /// it.
    pub fn captureApproval(self: *Writer) product_task.protocol.PersistResult {
        const candidate = self.captureCandidate(null) catch |err| return .{ .failed = err };
        return .{ .capture = candidate };
    }

    /// Starts a due readback, else hands a pending projection to the approval
    /// lane when nothing blocks.
    pub fn flushProjection(self: *Writer) void {
        self.pumpReadback();
        if (self.gate(.background_projection) != .open) return;
        // A file added to the outputs waited for the lane. It is saved first,
        // by the drain that follows this pass, and the rest with it.
        if (self.controlConst().file_actions.waitsForHistory()) return;
        self.queueProjection() catch |err| switch (err) {
            error.QueueFull, error.TaskBusy => {},
            else => self.markWriteFailed(.unknown),
        };
    }

    /// Whether the user's "recover history" has anything to do.
    pub fn recoveryAvailable(self: *const Writer) bool {
        const c = self.controlConst();
        if (c.task_persistence.restore_incompatible) return false;
        if (!c.task_persistence.enabled) return false;
        if (c.task_runtime.approvalHistoryWorkerActive()) return false;
        return switch (self.health) {
            // Usually over by the next start, so only a start that follows
            // another one like it lets the user give the history up.
            .read_failed => c.task_persistence.restore_unread_before,
            .corrupt, .write_failed, .outcome_unknown => true,
            .unavailable, .ready, .degraded => false,
        };
    }

    /// One record of a recovery the user asked for that failed: the step,
    /// the error where the step returned one, and who acts on it.
    fn recordRecoveryFailed(c: *const Runtime, stage: enum { readback, projection, build, credential, store }, err: ?anyerror, origin: product_log.Origin) void {
        const sink = c.log_sink orelse return;
        sink.record(.@"error", .@"storage.recovery_failed", .{
            .store = product_log.Store.history,
            .stage = stage,
            .@"error" = err,
            .origin = origin,
        });
    }

    /// The user's "recover history".
    pub fn recover(self: *Writer, expected_revision: u64) PersistenceRecoveryOutcome {
        const c = self.control();
        c.syncLifecycle();
        if (c.shutting_down) return .shutting_down;
        if (expected_revision != c.revision) return .stale_revision;
        // An unknown write owns the indeterminate history transaction. Read
        // it back on the bounded executor now, whatever the backoff says;
        // never quarantine or rewrite it.
        if (self.readbackTarget()) |target| {
            if (self.readback != null) return .outcome_unknown;
            self.startReadback(target) catch |err| {
                recordRecoveryFailed(c, .readback, err, .internal);
                return .unavailable;
            };
            c.bumpRevision();
            return .outcome_unknown;
        }
        if (self.dirty and !self.blocked() and self.health == .write_failed) {
            self.queueProjection() catch |err| {
                recordRecoveryFailed(c, .projection, err, .internal);
                return .unavailable;
            };
            c.bumpRevision();
            return .outcome_unknown;
        }
        if (self.blocked()) return .unavailable;
        if (!self.recoveryAvailable()) return switch (self.health) {
            .ready, .degraded => .not_required,
            else => .unavailable,
        };
        var scratch = c.buildTaskStateWire() catch |err| {
            recordRecoveryFailed(c, .build, err, .internal);
            return .failed;
        };
        defer scratch.deinit();
        // The history to write names a credential: refused, never written.
        if (c.containsKnownHistoryCredential(scratch.state, scratch.preserved)) {
            recordRecoveryFailed(c, .credential, null, .internal);
            return .failed;
        }
        var candidate: task_persistence.Candidate = .{ .value = scratch.state, .preserved = scratch.preserved };
        return switch (c.task_persistence.recover(&candidate)) {
            .committed => recovered: {
                self.setHealth(.ready, .unknown);
                self.dirty = false;
                c.bumpRevision();
                break :recovered .recovered;
            },
            .failed => failed: {
                if (candidate.readable) break :failed .readable;
                recordRecoveryFailed(c, .store, null, candidate.failure_origin);
                break :failed .failed;
            },
            .outcome_unknown => unknown: {
                // No token: the store could not settle a write of its own
                // first, and wrote nothing of this one.
                self.ordinary_unknown = candidate.token orelse break :unknown .unavailable;
                self.setHealth(.outcome_unknown, .unknown);
                c.bumpRevision();
                break :unknown .outcome_unknown;
            },
        };
    }

    /// A restore's confirmed write (`persist.restore_adoption`): the writer
    /// captures what the Task's record now says, and Task queues it on its
    /// approval lane. Its outcome when unknown stays frozen until a readback
    /// decides it (§1.5).
    pub fn captureRecoveryBinding(self: *Writer) product_task.protocol.PersistResult {
        const c = self.control();
        switch (self.gate(.recovery_binding)) {
            .not_configured => return .committed,
            .unavailable => return .{ .failed = error.TaskPersistenceUnavailable },
            .busy => return .writer_busy,
            .open => {},
            .outcome_unknown => unreachable,
        }
        if (!c.task_runtime.approvalJobCapacityAvailable()) return .writer_busy;
        const candidate = self.captureCandidate(null) catch |err| return .{ .failed = err };
        return .{ .capture = candidate };
    }

    /// A model selection's confirmed write. Its token when the outcome is
    /// unknown is Task's: the selection stays prepared until a readback on
    /// the approval lane decides it.
    pub fn commitModelIntent(self: *Writer) Error!?task_persistence.CommitToken {
        const c = self.control();
        var scratch = try c.buildTaskStateWire();
        defer scratch.deinit();
        if (c.containsKnownHistoryCredential(scratch.state, scratch.preserved)) return error.TaskStoreEncodeFailed;
        var candidate: task_persistence.Candidate = .{ .value = scratch.state, .preserved = scratch.preserved };
        switch (c.task_persistence.commitConfirmed(&candidate)) {
            .committed => {
                self.setHealth(.ready, .unknown);
                return null;
            },
            .failed => {
                self.markWriteFailed(candidate.failure_origin);
                return error.TaskPersistenceFailed;
            },
            .outcome_unknown => {
                // No token: refused before prepare, as in `commit`.
                const token = candidate.token orelse return error.TaskBusy;
                self.dirty = true;
                self.setHealth(.outcome_unknown, .unknown);
                c.bumpRevision();
                return token;
            },
        }
    }

    /// An Inbox handoff's confirmed commit. On an unknown outcome the
    /// transaction waits, concealed, for the readback.
    pub fn commitHandoff(self: *Writer, transaction: *HandoffTransaction) Error!void {
        const c = self.control();
        if (transaction.plan.ids.items.len == 0) {
            transaction.plan.deinit(c.allocator);
            return;
        }
        self.commit(null, .required, transaction) catch |err| {
            if (err == error.TaskPersistenceOutcomeUnknown) {
                if (transaction.created) |*created| created.task.conceal();
                self.pending_handoff = transaction.*;
            } else c.finishHandoff(transaction, false);
            return err;
        };
        c.finishHandoff(transaction, true);
        c.bumpRevision();
    }

    /// A handoff whose outcome no readback decided before shutdown: the
    /// database witness decides on the next launch.
    pub fn releaseHandoff(self: *Writer) void {
        const c = self.control();
        if (self.pending_handoff) |*tx| {
            // Release the staged Session before its runtime goes away.
            if (tx.created) |*created| created.task.reveal();
            c.finishHandoff(tx, false);
        }
    }

    pub fn commitIfConfigured(self: *Writer, purpose: HistoryWritePurpose) Error!void {
        const c = self.control();
        if (self.health == .unavailable and
            !c.task_persistence.enabled and
            !c.task_persistence.restore_failed)
            return;
        return self.commit(null, purpose, null);
    }

    pub fn commitBestEffort(self: *Writer) Error!void {
        self.commitIfConfigured(.projection) catch |err| return switch (err) {
            error.TaskBusy => {},
            error.TaskPersistenceOutcomeUnknown,
            error.TaskPersistenceUnavailable,
            error.TaskPersistenceFailed,
            => {},
            else => err,
        };
    }

    /// A best-effort commit of what changed. A writer that is busy keeps the
    /// change for its next write.
    pub fn commitProjection(self: *Writer) void {
        const c = self.control();
        self.commitIfConfigured(.projection) catch |err| switch (err) {
            error.TaskBusy => {},
            error.TaskPersistenceOutcomeUnknown,
            error.TaskPersistenceUnavailable,
            error.TaskPersistenceFailed,
            => {},
            else => {
                if (self.health.operational()) {
                    self.setHealth(.write_failed, .unknown);
                    c.bumpRevision();
                }
            },
        };
    }

    /// Makes a write that failed again, for a command that may need a Session:
    /// none is restored while the last write failed, and the lane does not write
    /// again on its own. The command's own write comes only after that.
    pub fn retryFailedWrite(self: *Writer) void {
        if (self.health == .write_failed) self.commitProjection();
    }

    pub fn setHealth(self: *Writer, health: TaskPersistenceHealth, origin: product_log.Origin) void {
        const c = self.control();
        const previous = self.health;
        if (previous == health) return;
        self.health = health;
        product_log.storageHealthChanged(c.log_sink, .history, previous, health, origin);
    }

    /// A write that failed. A history that was not taken gets none, so it
    /// keeps saying why.
    pub fn markWriteFailed(self: *Writer, origin: product_log.Origin) void {
        const c = self.control();
        if (self.health == .write_failed or self.untaken()) return;
        self.setHealth(.write_failed, origin);
        c.bumpRevision();
    }

    /// A whole-history commit holds the main thread. One that takes longer
    /// than a frame is recorded, at most once an hour; the others in between
    /// are counted, so the log shows when real histories reach that size.
    fn noteCommitDuration(self: *Writer, started_ms: ?u64, rows: usize) void {
        const c = self.control();
        const sink = c.log_sink orelse return;
        const now_ms = c.run_clock.now() orelse return;
        const duration_ms = now_ms -| (started_ms orelse return);
        if (duration_ms <= SlowHistoryCommits.threshold_ms) return;
        const slow = &self.slow_commits;
        if (slow.next_record_ms) |next| if (now_ms < next) {
            slow.suppressed +|= 1;
            return;
        };
        sink.record(.info, .@"task.history_commit_slow", .{
            .duration_ms = duration_ms,
            .history_rows = rows,
            .history_bytes = c.projection_bytes,
            .suppressed = slow.suppressed,
        });
        slow.* = .{ .next_record_ms = now_ms +| SlowHistoryCommits.interval_ms };
    }

    fn recordInvariantRejected(self: *Writer, failure: task_persistence.ValidationFailure) void {
        if (self.control().log_sink) |sink| sink.record(.@"error", .@"task.history_invariant_rejected", .{
            .scope = failure.scope,
            .code = failure.code,
            .origin = product_log.Origin.internal,
        });
    }

    /// A checkpoint's commit, or the record of an export that failed. A busy
    /// writer does not hold the checkpoint: its owner keeps it and asks again
    /// on a later pass.
    pub fn commitCheckpoint(self: *Writer, checkpoint_override: ?CheckpointPersistenceOverride) product_task.CheckpointCommit {
        // Only the gate says busy. Past it, every error is this commit's own.
        if (self.gate(.checkpoint) == .busy) {
            self.dirty = true;
            return .busy;
        }
        self.commit(checkpoint_override, .checkpoint, null) catch |err| return switch (err) {
            error.TaskPersistenceOutcomeUnknown => .outcome_unknown,
            else => .failed,
        };
        return .committed;
    }

    pub fn commitWith(self: *Writer, checkpoint_override: ?CheckpointPersistenceOverride, purpose: HistoryWritePurpose) Error!void {
        return self.commit(checkpoint_override, purpose, null);
    }

    /// One whole-history commit on the main thread.
    pub fn commit(self: *Writer, checkpoint_override: ?CheckpointPersistenceOverride, purpose: HistoryWritePurpose, transaction: ?*HandoffTransaction) Error!void {
        const c = self.control();
        const started_ms = c.run_clock.now();
        switch (self.gate(purpose.writeKind())) {
            .open => {},
            .outcome_unknown => return error.TaskPersistenceOutcomeUnknown,
            .busy => {
                // During an approval transaction, ordinary lifecycle facts
                // join the existing bounded history writer. Even a gap
                // between its jobs must not turn cancel/terminal
                // reconciliation into synchronous disk I/O.
                if (purpose != .required) self.dirty = true;
                return error.TaskBusy;
            },
            // Only a checkpoint is told so: history is frozen behind an
            // unknown outcome.
            .unavailable => {
                self.dirty = true;
                return error.TaskPersistenceUnavailable;
            },
            .not_configured => unreachable,
        }
        // Retry failed memory scrubs using the Store's retained credential
        // lease, even if its execution owner has already retired.
        c.syncHistoryCredentials(&.{}, null);
        if (!self.health.allowsWrite(.after_readback)) return error.TaskPersistenceUnavailable;
        var scratch = c.buildTaskStateWireWithCheckpoint(checkpoint_override) catch |err| {
            self.markWriteFailed(if (err == error.OutOfMemory) .internal else .unknown);
            return err;
        };
        defer scratch.deinit();
        if (transaction) |tx| tx.plan.project(scratch.state.tasks);
        const persistence_limits = c.taskPersistenceLimits();
        const invalid = task_persistence.validateCandidate(c.allocator, &scratch.state, persistence_limits) catch |err| {
            self.markWriteFailed(.internal);
            return err;
        };
        if (invalid) |failure| {
            self.recordInvariantRejected(failure);
            self.markWriteFailed(.internal);
            return error.TaskStoreEncodeFailed;
        }
        // The store refuses a candidate holding a known credential. It holds
        // every credential synchronized above, and retired ones besides.
        var candidate: task_persistence.Candidate = .{ .value = scratch.state, .preserved = scratch.preserved };
        if (transaction) |tx| candidate.header_scope = .{ .task_ids = tx.plan.ids.items, .created_workspace = tx.workspace };
        const outcome = if (transaction != null) c.task_persistence.commitConfirmed(&candidate) else c.task_persistence.commit(&candidate);
        switch (outcome) {
            .committed => {
                self.dirty = false;
                self.event_pending = false;
                if (self.health != .ready) {
                    self.setHealth(.ready, .unknown);
                    c.bumpRevision();
                }
                self.noteCommitDuration(started_ms, candidate.rows);
            },
            .failed => {
                if (candidate.failure) |failure| self.recordInvariantRejected(failure);
                self.markWriteFailed(if (candidate.failure != null) .internal else candidate.failure_origin);
                return error.TaskPersistenceFailed;
            },
            .outcome_unknown => {
                // Without a token the store refused before it prepared,
                // behind a write of its own the writer does not wait on:
                // nothing was written, so this is the busy answer.
                self.ordinary_unknown = candidate.token orelse {
                    if (purpose != .required) self.dirty = true;
                    return error.TaskBusy;
                };
                self.setHealth(.outcome_unknown, .unknown);
                c.bumpRevision();
                return error.TaskPersistenceOutcomeUnknown;
            },
        }
    }
};
