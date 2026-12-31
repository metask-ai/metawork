//! Product Schedule live aggregate.
//!
//! Owns bounded Schedule state, persistence transactions, timer policy and
//! occurrence transitions. Cross-aggregate Task launch and terminal lookup
//! remain callback-scoped Product Control orchestration.

const log = @import("metawork_log_contract");
const std = @import("std");
const builtin = @import("builtin");
const models_contract = @import("metawork_product_models_contract");
const state = @import("product_schedule_state");
const persistence = @import("product_schedule_persistence");
const view = @import("product_schedule_view");

const preflight_retry_seconds: u64 = 60;

pub const Recurrence = state.Recurrence;
pub const LocalRecurrence = state.LocalRecurrence;
pub const calendarDayMask = state.calendarDayMask;
pub const LocalParts = state.LocalParts;
pub const localInstant = state.localInstant;
pub const localParts = state.localParts;
pub const localMinute = state.localMinute;
pub const daysInMonth = state.daysInMonth;
pub const TimeZone = state.TimeZone;
pub const CalendarFrequency = state.CalendarFrequency;
pub const Protocol = state.Protocol;
pub const PermissionProfile = state.PermissionProfile;
pub const Definition = state.Definition;
const Occurrence = state.Occurrence;
const OccurrenceSource = state.OccurrenceSource;
pub const TaskOutcome = state.OccurrenceTaskOutcome;
const OccurrenceTaskOutcome = TaskOutcome;
pub const TaskCause = state.OccurrenceTaskCause;
pub const FailureReason = state.FailureReason;
pub const Health = state.Health;
pub const TextProjection = view.TextProjection;
pub const ViewError = view.Error;

pub const Error = state.Error || persistence.Error || error{
    ScheduleTimerUnavailable,
    ScheduledTaskPersistenceUnavailable,
    ScheduledTaskPersistenceFailed,
    ScheduledTaskPersistenceOutcomeUnknown,
    PreviousTaskActive,
    /// The binding waits or holds: nothing was started or recorded.
    ScheduledTaskBindingWaiting,
    /// The binding cannot run as it is and nothing started. A manual run of
    /// a plan that would stop has stopped it; one that would skip, or of a
    /// paused or finished plan, recorded nothing.
    ScheduledTaskBindingGone,
};

pub const Limits = struct {
    max_items: usize,
    max_projection_bytes: usize,
    /// A definition's title and instruction (`Definition.normalizedTitle`,
    /// `normalizedInstruction`), applied by the Store on create and update.
    max_title_bytes: usize = std.math.maxInt(usize),
    max_input_bytes: usize = std.math.maxInt(usize),
};

pub const PersistenceCommit = enum { committed, failed, environment_failed, outcome_unknown };

pub const Persistence = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    restored_bytes: ?[]const u8 = null,
    restore_error: ?anyerror = null,
    commit_fn: *const fn (?*anyopaque, []const u8) PersistenceCommit = unsupportedCommit,
    /// Sets a file aside whose bytes could not be decoded.
    set_aside_fn: *const fn (?*anyopaque, anyerror) anyerror!void = unsupportedSetAside,

    fn commit(self: Persistence, bytes: []const u8) PersistenceCommit {
        if (!self.enabled) return .failed;
        return self.commit_fn(self.context, bytes);
    }

    fn setAside(self: Persistence, reason: anyerror) !void {
        if (!self.enabled) return error.Unsupported;
        return self.set_aside_fn(self.context, reason);
    }

    fn unsupportedCommit(_: ?*anyopaque, _: []const u8) PersistenceCommit {
        return .failed;
    }

    fn unsupportedSetAside(_: ?*anyopaque, _: anyerror) anyerror!void {
        return error.Unsupported;
    }
};

pub const PersistenceHealth = enum {
    unavailable,
    ready,
    read_failed,
    corrupt,
    write_failed,
    outcome_unknown,
};

pub const PersistenceRecoveryOutcome = enum {
    recovered,
    unavailable,
    failed,
    outcome_unknown,
};

fn recordPersistenceBlocked(sink: ?log.Sink, health: PersistenceHealth, origin: log.Origin) void {
    if (sink) |observer| observer.record(.@"error", .@"schedule.persistence_blocked", .{ .health = health, .origin = origin });
}

fn bootstrapStore(
    allocator: std.mem.Allocator,
    limits: state.Limits,
    persistence_capability: Persistence,
    health: *PersistenceHealth,
    sink: ?log.Sink,
) Error!state.Store {
    errdefer |err| if (health.* == .ready) log.storageOpenFailed(sink, .schedules, err);

    if (persistence_capability.restore_error) |err|
        recordPersistenceBlocked(sink, health.*, log.storageFailureOrigin(err));
    if (health.* != .ready or persistence_capability.restored_bytes == null)
        return state.Store.init(allocator, limits);
    return persistence.decode(
        allocator,
        persistence_capability.restored_bytes.?,
        limits,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // The user starts again from no schedules, with the old file kept.
        // While it cannot be set aside it is never written over.
        persistence_capability.setAside(err) catch |failure| {
            health.* = .corrupt;
            log.storageOpenFailed(sink, .schedules, failure);
            recordPersistenceBlocked(sink, health.*, log.storageFailureOrigin(failure));
        };
        return state.Store.init(allocator, limits);
    };
}

pub const Timer = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    now_unix_seconds: *const fn (?*anyopaque) ?u64 = noClock,
    arm: *const fn (?*anyopaque, u64) bool = noArm,
    cancel: *const fn (?*anyopaque) void = noCancel,

    fn now(self: Timer) ?u64 {
        if (!self.enabled) return null;
        return self.now_unix_seconds(self.context);
    }

    fn armAt(self: Timer, due: u64) bool {
        return self.enabled and self.arm(self.context, due);
    }

    fn cancelCurrent(self: Timer) void {
        if (self.enabled) self.cancel(self.context);
    }
};

fn noClock(_: ?*anyopaque) ?u64 {
    return null;
}
fn noArm(_: ?*anyopaque, _: u64) bool {
    return false;
}
fn noCancel(_: ?*anyopaque) void {}

/// `skipped`: the previous run is still active. `model_unavailable`: the
/// bound model is gone, so this run was skipped and the plan stays enabled.
/// `completed_unapproved`: the run finished, and a step of it was denied
/// because nobody approved it in time.
pub const NotificationKind = enum { completed, completed_unapproved, failed, skipped, model_unavailable, needs_attention };
pub const Notification = struct {
    scheduled_task_id: u64,
    task_id: u64 = 0,
    title: []const u8,
    kind: NotificationKind,
};

pub const Notifier = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    notify_fn: *const fn (?*anyopaque, Notification) bool = noNotification,

    fn notify(self: Notifier, value: Notification) bool {
        return self.enabled and self.notify_fn(self.context, value);
    }
};

fn noNotification(_: ?*anyopaque, _: Notification) bool {
    return false;
}

pub const Configuration = struct {
    log_sink: ?log.Sink = null,
    timer: Timer = .{},
    persistence: Persistence = .{},
    notifier: Notifier = .{},
};

pub const MutableProjection = struct {
    title: []u8,
    title_redacted: *bool,
    binding_model: []u8,
    input: []u8,
    input_redacted: *bool,
};

pub const Redaction = struct {
    context: *anyopaque,
    redact_fn: *const fn (*anyopaque, MutableProjection, []const u8) bool,
    contains_fn: *const fn (*anyopaque, []const u8) bool,

    fn redact(
        self: Redaction,
        item: *state.Item,
        additional_credential: []const u8,
    ) bool {
        return self.redact_fn(self.context, .{
            .title = item.title,
            .title_redacted = &item.title_redacted,
            .binding_model = item.bindingModelMutable(),
            .input = item.input.value,
            .input_redacted = &item.input.redacted,
        }, additional_credential);
    }

    fn contains(self: Redaction, bytes: []const u8) bool {
        return self.contains_fn(self.context, bytes);
    }
};

pub const ModelBinding = state.Binding;

/// What one definition's binding allows now. Product Control decides it from
/// one Account sample and the current catalog; Schedule only acts on it, and
/// only when a definition is due or a user command names it.
pub const Admission = union(enum) {
    /// Run on this exact catalog generation.
    run: u64,
    /// The Account or the catalog is on its way: retry on the preflight
    /// interval without consuming the point.
    wait,
    catalog_loading,
    /// Nothing changes until the Account does: no login, or the current
    /// catalog belongs to another account. Excluded from timer selection.
    hold: Hold,
    /// The bound source no longer lists this model, or lists it under
    /// another protocol. It may come back, so a plan with later runs goes on.
    skip,
    /// The bound source identity is gone for good.
    stop,

    pub const Hold = enum { signed_out, other_account };

    fn deferredReason(self: Admission) ?state.Deferral.Reason {
        return switch (self) {
            .wait => .wait,
            .catalog_loading => .catalog_loading,
            .hold => |reason| switch (reason) {
                .signed_out => .signed_out,
                .other_account => .other_account,
            },
            .skip, .stop, .run => null,
        };
    }
};

/// Callback-scoped per-definition authority; never a global model binding.
/// It has no default: whoever builds one says what a binding allows.
pub const ExecutionBinding = struct {
    available: bool,
    automatic_workspace_available: bool,
    context: ?*const anyopaque,
    admit_fn: *const fn (?*const anyopaque, ModelBinding) Admission,
    /// The effort the plan's next occurrence uses; none for a model that
    /// offers none.
    effort_fn: ?*const fn (?*const anyopaque, ModelBinding) ?state.ReasoningEffort = null,

    pub fn admit(self: ExecutionBinding, binding: ModelBinding) Admission {
        return self.admit_fn(self.context, binding);
    }

    pub fn effort(self: ExecutionBinding, binding: ModelBinding) ?state.ReasoningEffort {
        return (self.effort_fn orelse return null)(self.context, binding);
    }
};

const Trigger = struct {
    id: u64,
    planned_at_unix_seconds: u64,
    triggered_at_unix_seconds: u64,
    source: OccurrenceSource,
    catch_up: ?struct { recurrence: Recurrence, first_due: u64 } = null,

    fn recordHistoryFailure(self: Trigger, sink: ?log.Sink, err: Error) void {
        if (err == error.ScheduledOccurrenceCapacity)
            self.record(sink, .rejected, .capacity_reached, 0, .internal);
    }

    fn record(self: Trigger, sink: ?log.Sink, result: state.OccurrenceResult, reason: ?FailureReason, task_id: u64, origin: ?log.Origin) void {
        const observer = sink orelse return;
        const level: log.Level = switch (result) {
            .submitted => .info,
            .skipped => .warn,
            .rejected => .@"error",
            .claimed => unreachable, // Intermediate claim, before the launch result.
        };
        const missed: ?u64 = if (self.catch_up) |due| due.recurrence.missedPoints(due.first_due, self.planned_at_unix_seconds) else 0;
        observer.record(level, .@"schedule.occurrence", .{
            .schedule_id = self.id,
            .source = self.source,
            .result = result,
            .reason = reason,
            .late_s = self.triggered_at_unix_seconds -| self.planned_at_unix_seconds,
            .missed_points = missed,
            .task_id = task_id,
            .origin = origin,
        });
    }
};

const Claim = struct {
    allocator: std.mem.Allocator,
    id: u64,
    planned_at_unix_seconds: u64,
    source: OccurrenceSource,
    title: []u8,
    input: []u8,
    source_id: []u8,
    model_id: []u8,
    source_generation: u64,
    catalog_generation: u64,
    protocol: Protocol,
    reasoning_effort: state.KeptReasoningEffort,
    permission_profile: PermissionProfile,
    completion: ?state.Store,

    pub fn deinit(self: *Claim) void {
        if (self.completion) |*candidate| candidate.deinit();
        self.allocator.free(self.title);
        self.allocator.free(self.input);
        self.allocator.free(self.source_id);
        self.allocator.free(self.model_id);
        self.* = undefined;
    }
};

const PendingLaunch = struct {
    claim: Claim,
    trigger: Trigger,
};

const PendingCompletion = struct {
    scheduled_task_id: u64,
    planned_at_unix_seconds: u64,
    source: OccurrenceSource,
    task_id: u64,
};

const CompletionResolution = struct {
    pending: PendingCompletion,
    outcome: OccurrenceTaskOutcome,
    unapproved_steps: bool = false,
};

/// What Product Control's preflight judges and its launch starts: the
/// claimed occurrence's definition and the binding the due-time judgment
/// admitted. Schedule owns the occurrence's order; it never opens a Task
/// itself.
pub const TaskLaunch = struct {
    source: OccurrenceSource,
    title: []const u8,
    input: []const u8,
    model_ref: models_contract.ModelRef,
    source_generation: u64,
    /// The catalog generation the due-time judgment admitted; the launch
    /// resolves against it rather than judging again.
    catalog_generation: u64,
    protocol: Protocol,
    /// The plan's own: the Task starts with it.
    reasoning_effort: state.KeptReasoningEffort = .unset,
    permission_profile: PermissionProfile,
};

pub const TaskTerminal = struct {
    outcome: TaskOutcome,
    cause: ?TaskCause = null,
    /// A step of the Run was denied because nobody approved it in time.
    unapproved_steps: bool = false,
};

pub const TaskObservation = union(enum) {
    pending,
    unavailable,
    terminal: TaskTerminal,
};

/// A claimed occurrence's launch that started no Run: why, in Schedule's
/// terms, and the Task it left (0 for none). The launcher keeps its own
/// cause.
pub const TaskLaunchRejection = struct {
    reason: FailureReason,
    task_id: u64,
};

/// What Product Control's launch of a claimed occurrence came to, handed
/// back with `settleLaunch`.
pub const TaskLaunchOutcome = union(enum) {
    submitted: u64,
    rejected: TaskLaunchRejection,
};

/// What Product Control's preflight found before the claim, as the closed
/// set Schedule acts on. Schedule never sees another aggregate's error.
pub const TaskPreflight = union(enum) {
    ready,
    /// Task history cannot take the launch's required write now.
    wait,
    /// Not now: try again at the next retry point.
    retry: PreflightRetry,
    /// Judging the launch ran out of memory; the due point is spent.
    out_of_memory,
};

pub const PreflightRetry = enum {
    /// The execution cannot run now.
    unavailable,
    /// The model's route changed since the due-time judgment.
    execution_changed,
};

/// What a trigger reports when it starts nothing: Schedule's own errors and
/// the preflight's categories. A launch Product Control makes after the
/// claim reports through `settleLaunch` instead.
pub const TriggerError = Error || error{
    /// Task history cannot take a required write now; a timed due point
    /// waits for the history writer to release it.
    ScheduleAdmissionWaiting,
    ScheduledTaskPreflightUnavailable,
    ScheduledTaskExecutionChanged,
};

/// Callback-scoped access to the Task aggregate within Schedule's calls:
/// queries, and one registration. None changes a Task while Schedule's
/// transaction is open; Product Control launches a claimed occurrence once
/// the trigger has returned. Runtime never retains it.
pub const TaskEffects = struct {
    context: *anyopaque,
    has_active_fn: *const fn (*anyopaque, u64) bool,
    preflight_fn: *const fn (*anyopaque, TaskLaunch) TaskPreflight,
    observe_fn: *const fn (*anyopaque, u64) TaskObservation,
    /// Query: the Task's active Run is still its occurrence's own Run, the
    /// one nobody may be watching (not a Run the user started there).
    unattended_run_fn: *const fn (*anyopaque, u64) bool,
    /// Query: the Task's active Run is an occurrence's Run with an approval
    /// request pending, which nobody may answer.
    awaiting_approval_fn: *const fn (*anyopaque, u64) bool,
    /// Query: that request waits on a person now.
    waiting_on_user_fn: *const fn (*anyopaque, u64) bool,
    /// Registers, and only registers, that the Task's plan is due again:
    /// the Task ends the waiting request unanswered in its own next pass.
    /// Never changes the Task while Schedule's transaction is open.
    successor_due_fn: *const fn (*anyopaque, u64) void,

    fn hasActive(self: TaskEffects, task_id: u64) bool {
        return self.has_active_fn(self.context, task_id);
    }

    fn unattendedRun(self: TaskEffects, task_id: u64) bool {
        return self.unattended_run_fn(self.context, task_id);
    }

    fn awaitingApproval(self: TaskEffects, task_id: u64) bool {
        return self.awaiting_approval_fn(self.context, task_id);
    }

    fn waitingOnUser(self: TaskEffects, task_id: u64) bool {
        return self.waiting_on_user_fn(self.context, task_id);
    }

    fn successorDue(self: TaskEffects, task_id: u64) void {
        self.successor_due_fn(self.context, task_id);
    }

    fn observe(self: TaskEffects, task_id: u64) TaskObservation {
        return self.observe_fn(self.context, task_id);
    }
};

pub const Runtime = struct {
    log_sink: ?log.Sink = null,
    allocator: std.mem.Allocator,
    store: state.Store,
    timer: Timer,
    persistence: Persistence,
    persistence_health: PersistenceHealth,
    notifier: Notifier,
    background_available: bool = false,
    /// The alarm that is set; null when none is.
    alarm: ?struct {
        /// The time it was asked for.
        due: u64,
        /// The same, or the next second when that time was already past.
        rings_at: u64,
    } = null,
    changed: bool = false,
    /// Result of this reconciliation pass, including failures before persistence.
    completion_confirmation_failed_task: ?u64 = null,
    /// An occurrence claimed durably and not launched yet: a trigger only
    /// claims and registers it, Product Control launches it once Schedule's
    /// call has returned and settles the result back (`settleLaunch`).
    /// In memory only: a claim a crash leaves is interrupted at the next
    /// start (`settleInterruptedNoFail`).
    pending_launch: ?PendingLaunch = null,
    /// Whether the claims an earlier process left were settled.
    interrupted_settled: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        limits: Limits,
        configuration: Configuration,
    ) Error!Runtime {
        const state_limits: state.Limits = .{
            .max_items = limits.max_items,
            .max_projection_bytes = limits.max_projection_bytes,
            .max_title_bytes = limits.max_title_bytes,
            .max_input_bytes = limits.max_input_bytes,
        };
        var health: PersistenceHealth =
            if (configuration.persistence.enabled) .ready else .unavailable;
        if (configuration.persistence.restore_error != null) health = .read_failed;
        const store = try bootstrapStore(
            allocator,
            state_limits,
            configuration.persistence,
            &health,
            configuration.log_sink,
        );
        if (health == .ready) log.storageOpened(configuration.log_sink, .schedules, persistence.schema_version, 0);
        return .{
            .allocator = allocator,
            .store = store,
            .timer = configuration.timer,
            .persistence = configuration.persistence,
            .log_sink = configuration.log_sink,
            .persistence_health = health,
            .notifier = configuration.notifier,
        };
    }

    pub fn deinit(self: *Runtime) void {
        self.cancelTimer();
        if (self.pending_launch) |*pending| pending.claim.deinit();
        self.store.deinit();
        self.* = undefined;
    }

    pub fn now(self: *const Runtime) ?u64 {
        return self.timer.now();
    }

    pub fn resolveLocalRecurrence(self: *Runtime, input: LocalRecurrence, id: ?u64) Error!Recurrence {
        const now_unix_seconds = self.timer.now() orelse return error.ScheduleTimerUnavailable;
        const previous = if (id) |item_id|
            (self.store.find(item_id) orelse return error.UnknownScheduledTask).recurrence
        else
            null;
        return input.resolve(now_unix_seconds, previous);
    }

    /// A definition's title as the Store keeps it, within its limit.
    pub fn normalizedTitle(self: *const Runtime, value: []const u8) error{InvalidTaskTitle}![]const u8 {
        return Definition.normalizedTitle(value, self.store.max_title_bytes);
    }

    /// A definition's instruction as the Store keeps it, within its limit.
    pub fn normalizedInstruction(self: *const Runtime, value: []const u8) error{InvalidScheduledTaskInput}![]const u8 {
        return Definition.normalizedInstruction(value, self.store.max_input_bytes);
    }

    pub fn timerEnabled(self: *const Runtime) bool {
        return self.timer.enabled;
    }

    /// Whether plans can run here now: a timer, a ready store and the
    /// background wake.
    pub fn canRun(self: *const Runtime) bool {
        return self.timer.enabled and self.persistence_health == .ready and self.background_available;
    }

    fn setPersistenceHealth(self: *Runtime, health: PersistenceHealth, origin: log.Origin) void {
        log.storageHealthChanged(self.log_sink, .schedules, self.persistence_health, health, origin);
        if (self.persistence_health == .ready and health != .ready)
            recordPersistenceBlocked(self.log_sink, health, origin);
        self.persistence_health = health;
    }

    pub fn persistenceHealth(self: *const Runtime) PersistenceHealth {
        return self.persistence_health;
    }

    pub fn persistenceRecoveryAvailable(self: *const Runtime) bool {
        if (!self.persistence.enabled) return false;
        return switch (self.persistence_health) {
            // A file that could not be read is left for the next start.
            .corrupt, .write_failed, .outcome_unknown => true,
            .unavailable, .ready, .read_failed => false,
        };
    }

    /// One record of a recovery the user asked for that failed: the step,
    /// the error where the step returned one, and who acts on it.
    fn recordRecoveryFailed(self: *const Runtime, stage: enum { clone, allocate, encode, credential, set_aside, store }, err: ?anyerror, origin: log.Origin) void {
        const sink = self.log_sink orelse return;
        sink.record(.@"error", .@"storage.recovery_failed", .{
            .store = log.Store.schedules,
            .stage = stage,
            .@"error" = err,
            .origin = origin,
        });
    }

    pub fn recoverPersistence(
        self: *Runtime,
        redaction: Redaction,
    ) PersistenceRecoveryOutcome {
        if (!self.persistenceRecoveryAvailable()) return .unavailable;
        var candidate = self.store.clone(self.allocator) catch |err| {
            self.recordRecoveryFailed(.clone, err, .internal);
            return .failed;
        };
        var owned = true;
        defer if (owned) candidate.deinit();
        _ = candidate.interruptClaimedOccurrences();
        _ = redactStore(&candidate, redaction, "");
        const output = self.allocator.alloc(u8, persistence.max_store_bytes) catch |err| {
            self.recordRecoveryFailed(.allocate, err, .internal);
            return .failed;
        };
        defer self.allocator.free(output);
        const bytes = persistence.encode(output, &candidate) catch |err| {
            self.recordRecoveryFailed(.encode, err, .internal);
            return .failed;
        };
        // The schedules to write name a credential: refused, never written.
        if (redaction.contains(bytes)) {
            self.recordRecoveryFailed(.credential, null, .internal);
            return .failed;
        }
        // What is in memory is all the user has, so it is written again. Only
        // a damaged file holds something else, and is kept.
        if (self.persistence_health == .corrupt) self.persistence.setAside(error.ScheduledTaskStoreCorrupt) catch |err| {
            self.recordRecoveryFailed(.set_aside, err, log.storageFailureOrigin(err));
            return .failed;
        };
        switch (self.persistence.commit(bytes)) {
            .committed => {
                self.setPersistenceHealth(.ready, .unknown);
                self.replace(&candidate);
                owned = false;
                return .recovered;
            },
            .failed, .environment_failed => |result| {
                self.recordRecoveryFailed(.store, null, if (result == .environment_failed) .environment else .unknown);
                return .failed;
            },
            .outcome_unknown => {
                self.setPersistenceHealth(.outcome_unknown, .unknown);
                self.changed = true;
                return .outcome_unknown;
            },
        }
    }

    pub fn backgroundAvailable(self: *const Runtime) bool {
        return self.background_available;
    }

    /// Product Control remains the single owner of the global revision. This
    /// latch reports both committed Schedule state changes and health changes
    /// caused by a failed/uncertain persistence effect.
    pub fn takeChanged(self: *Runtime) bool {
        const changed = self.changed;
        self.changed = false;
        return changed;
    }

    pub fn setBackgroundAvailable(
        self: *Runtime,
        available: bool,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) bool {
        if (self.background_available == available) return false;
        self.background_available = available;
        self.changed = true;
        if (available) {
            _ = self.rearmNoFail(binding, redaction);
        } else self.cancelTimer();
        return true;
    }

    /// No alarm is set from here on, as also once the one that was has rung.
    pub fn cancelTimer(self: *Runtime) void {
        self.timer.cancelCurrent();
        self.alarm = null;
    }

    /// Whether the alarm that is set should have rung by now: the computer
    /// may have slept, and the alarm with it.
    pub fn alarmOverdue(self: *const Runtime) bool {
        const alarm = self.alarm orelse return false;
        return (self.timer.now() orelse return false) >= alarm.rings_at;
    }

    pub fn create(
        self: *Runtime,
        definition: Definition,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) Error!u64 {
        const current = self.timer.now() orelse return error.ScheduleTimerUnavailable;
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        const id = try candidate.create(definition, current);
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        _ = self.rearmNoFail(binding, redaction);
        return id;
    }

    pub fn update(
        self: *Runtime,
        id: u64,
        expected_epoch: u64,
        definition: Definition,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) Error!void {
        const current = self.timer.now() orelse return error.ScheduleTimerUnavailable;
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        try candidate.update(id, expected_epoch, definition, current);
        // Only the edited definition is judged; others wait for their own due time.
        _ = stopGoneBinding(&candidate, candidate.find(id).?, binding);
        _ = reconcileWorkspaceInStore(&candidate, binding);
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        _ = self.rearmNoFail(binding, redaction);
    }

    pub fn setEnabled(
        self: *Runtime,
        id: u64,
        expected_epoch: u64,
        enabled: bool,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) Error!bool {
        const current = self.timer.now() orelse return error.ScheduleTimerUnavailable;
        const existing = self.store.find(id) orelse
            return error.UnknownScheduledTask;
        if (expected_epoch == 0 or existing.epoch != expected_epoch)
            return error.ScheduledTaskEpochMismatch;
        if (existing.health == .needs_attention)
            return error.ScheduledTaskNeedsAttention;
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        try candidate.setEnabled(id, expected_epoch, enabled, current);
        _ = stopGoneBinding(&candidate, candidate.find(id).?, binding);
        _ = reconcileWorkspaceInStore(&candidate, binding);
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        _ = self.rearmNoFail(binding, redaction);
        return self.store.find(id).?.enabled;
    }

    pub fn delete(
        self: *Runtime,
        id: u64,
        expected_epoch: u64,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) Error!void {
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        try candidate.delete(id, expected_epoch);
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        _ = self.rearmNoFail(binding, redaction);
    }

    pub fn runNow(
        self: *Runtime,
        id: u64,
        expected_epoch: u64,
        binding: ExecutionBinding,
        redaction: Redaction,
        tasks: TaskEffects,
    ) TriggerError!void {
        try self.validateManual(id, expected_epoch);
        const current = self.timer.now() orelse return error.ScheduleTimerUnavailable;
        const launch = self.triggerOccurrence(.{
            .id = id,
            .planned_at_unix_seconds = current,
            .triggered_at_unix_seconds = current,
            .source = .manual,
        }, binding, tasks, redaction) catch |err| {
            if (err == error.ScheduledOccurrenceCapacity)
                self.stopForOccurrenceCapacity(id, redaction);
            return err;
        };
        // A manual run that starts nothing reports why.
        std.debug.assert(launch);
    }

    /// Triggers what is due now. True when it claimed an occurrence whose
    /// launch is pending: `settleLaunch` then rearms the timer.
    pub fn onTimer(
        self: *Runtime,
        binding: ExecutionBinding,
        redaction: Redaction,
        tasks: TaskEffects,
    ) bool {
        const due = self.dueNow(binding, redaction) orelse return false;
        const launch = self.triggerOccurrence(due, binding, tasks, redaction) catch |err| {
            if (err == error.ScheduledOccurrenceCapacity) {
                self.stopForOccurrenceCapacity(due.id, redaction);
            } else if (err == error.ScheduleAdmissionWaiting) {
                self.store.find(due.id).?.waiting_for_task_history = true;
            } else if (!self.timerGoesOnAfterFailure(due)) return false;
            _ = self.rearmNoFail(binding, redaction);
            return false;
        };
        if (launch) return true;
        _ = self.rearmNoFail(binding, redaction);
        return false;
    }

    /// After a timed due point started nothing: a confirmed rejection
    /// consumed it, so the timer goes on for the other definitions, but an
    /// unclaimed due point is never replayed.
    fn timerGoesOnAfterFailure(self: *Runtime, due: Trigger) bool {
        const item = self.store.find(due.id).?;
        const rejected = if (item.last_occurrence) |occurrence|
            occurrence.result == .rejected and occurrence.source == .timer and
                occurrence.planned_at_unix_seconds == due.planned_at_unix_seconds
        else
            false;
        if (self.persistence_health != .ready or
            (!rejected and item.preflight_retry_at_unix_seconds == null))
        {
            self.cancelTimer();
            return false;
        }
        return true;
    }

    /// The claimed occurrence whose launch is pending, borrowed until
    /// `settleLaunch`.
    pub fn pendingLaunch(self: *const Runtime) ?TaskLaunch {
        const pending = &(self.pending_launch orelse return null);
        const claim = &pending.claim;
        return .{
            .source = claim.source,
            .title = claim.title,
            .input = claim.input,
            .model_ref = .{ .source_id = claim.source_id, .model_id = claim.model_id },
            .source_generation = claim.source_generation,
            .catalog_generation = claim.catalog_generation,
            .protocol = claim.protocol,
            .reasoning_effort = claim.reasoning_effort,
            .permission_profile = claim.permission_profile,
        };
    }

    /// Records what the pending launch came to and persists it with the
    /// state reserved at the claim; a timed launch then rearms the timer.
    pub fn settleLaunch(
        self: *Runtime,
        outcome: TaskLaunchOutcome,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) void {
        const pending = self.pending_launch.?;
        self.pending_launch = null;
        var claim = pending.claim;
        defer claim.deinit();
        const trigger = pending.trigger;
        const id = claim.id;
        const completion = &claim.completion.?;
        switch (outcome) {
            .submitted => |task_id| {
                completion.finalizeClaimSubmitted(
                    completion.find(claim.id) orelse unreachable,
                    claim.planned_at_unix_seconds,
                    claim.source,
                    task_id,
                ) catch unreachable;
                _ = self.retainExternalResult(completion, redaction);
                claim.completion = null;
                trigger.record(self.log_sink, .submitted, null, task_id, null);
                if (trigger.source == .timer and trigger.catch_up.?.recurrence == .once) {
                    if (self.log_sink) |sink| sink.record(.info, .@"schedule.completed", .{ .schedule_id = id });
                }
            },
            .rejected => |failure| {
                completion.finalizeClaimRejected(
                    completion.find(claim.id) orelse unreachable,
                    claim.planned_at_unix_seconds,
                    claim.source,
                    failure.reason,
                    failure.task_id,
                ) catch unreachable;
                trigger.record(self.log_sink, .rejected, failure.reason, failure.task_id, failure.reason.origin());
                const committed = self.retainExternalResult(completion, redaction);
                claim.completion = null;
                if (committed) _ = self.notifier.notify(.{
                    .scheduled_task_id = claim.id,
                    .task_id = failure.task_id,
                    .title = self.store.find(claim.id).?.title,
                    .kind = .needs_attention,
                });
            },
        }
        if (trigger.source != .timer) return;
        if (outcome == .rejected and !self.timerGoesOnAfterFailure(trigger)) return;
        _ = self.rearmNoFail(binding, redaction);
    }

    pub fn hasTaskHistoryWaits(self: *const Runtime) bool {
        for (self.store.items) |*entry| {
            if (entry.*) |*item| if (item.waiting_for_task_history) return true;
        }
        return false;
    }

    /// Only release waits established before a claim by the Task history writer.
    pub fn releaseTaskHistoryWaits(self: *Runtime) bool {
        var released = false;
        for (self.store.items) |*entry| {
            if (entry.*) |*item| if (item.waiting_for_task_history) {
                item.waiting_for_task_history = false;
                released = true;
            };
        }
        return released;
    }

    pub fn reconcileNoFail(
        self: *Runtime,
        binding: ExecutionBinding,
        redaction: Redaction,
        tasks: TaskEffects,
    ) bool {
        self.completion_confirmation_failed_task = null;
        var changed = self.settleInterruptedNoFail(redaction);
        changed = self.reconcileWorkspaceNoFail(binding, redaction) or changed;
        changed = self.reconcileCompletionNoFail(tasks, redaction) or changed;
        return changed;
    }

    /// An Account or Models fact changed. Nothing is judged or written for
    /// it: waits retry now and the timer is rearmed, so a held definition
    /// that can run again becomes due at once.
    pub fn refreshAdmissionNoFail(
        self: *Runtime,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) bool {
        for (self.store.items) |*entry| {
            if (entry.*) |*item| item.preflight_retry_at_unix_seconds = null;
        }
        return self.reconcileWorkspaceNoFail(binding, redaction);
    }

    /// A user's Models command replaced or removed a source identity. The
    /// enabled definitions on it that can never run again stop now, while the
    /// user is looking, instead of losing their next due point; nothing else
    /// is judged.
    pub fn stopGoneSourceNoFail(
        self: *Runtime,
        source_id: []const u8,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) bool {
        if (self.persistence_health != .ready) return false;
        var candidate = self.store.clone(self.allocator) catch return false;
        var owned = true;
        defer if (owned) candidate.deinit();
        var changed = false;
        for (candidate.items) |*entry| {
            const item = &(entry.* orelse continue);
            if (!std.mem.eql(u8, item.binding.source_id, source_id)) continue;
            changed = stopGoneBinding(&candidate, item, binding) or changed;
        }
        if (!changed) return false;
        // Like a source rebinding, the caller publishes and rearms next.
        self.commitCandidate(&candidate, redaction) catch return false;
        self.replace(&candidate);
        owned = false;
        return true;
    }

    /// True once no definition names `previous`. A store that cannot be written
    /// now answers from memory, its last confirmed content, as long as nothing
    /// has to move.
    pub fn rebindSourceNoFail(
        self: *Runtime,
        source_id: []const u8,
        previous: u64,
        next: u64,
        redaction: Redaction,
    ) bool {
        switch (self.persistence_health) {
            .ready, .write_failed, .outcome_unknown => {},
            // Without a store there is no definition.
            .unavailable => return true,
            // What is stored was never read.
            .read_failed, .corrupt => return false,
        }
        var candidate = self.store.clone(self.allocator) catch return false;
        var owned = true;
        defer if (owned) candidate.deinit();
        if (!candidate.rebindSource(source_id, previous, next)) return true;
        self.commitCandidate(&candidate, redaction) catch return false;
        self.replace(&candidate);
        owned = false;
        return true;
    }

    pub fn bindingAt(self: *Runtime, id: u64, expected_epoch: u64) Error!ModelBinding {
        const item = self.store.find(id) orelse return error.UnknownScheduledTask;
        if (expected_epoch == 0 or item.epoch != expected_epoch) return error.ScheduledTaskEpochMismatch;
        return item.bindingView();
    }

    pub fn epoch(self: *Runtime, id: u64) Error!u64 {
        return (self.store.find(id) orelse return error.UnknownScheduledTask).epoch;
    }

    /// One plan's definition and state, borrowed until the next mutation,
    /// for Product Control to show outside the Scheduled Tasks page. Text
    /// is as stored; the caller projects it as the page's projection does.
    pub const ItemView = struct {
        id: u64,
        epoch: u64,
        title: []const u8,
        input: []const u8,
        recurrence: Recurrence,
        /// The calendar rule's zone, or the zone the plan was made in.
        timezone: ?TimeZone,
        enabled: bool,
        health: Health,
        failure_reason: ?FailureReason,
        next_run_at_unix_seconds: ?u64,
        permission_profile: PermissionProfile,
        binding: ModelBinding,
    };

    pub fn itemView(self: *const Runtime, id: u64) ?ItemView {
        for (self.store.items) |*entry| {
            const value = &(entry.* orelse continue);
            if (value.id == id) return viewOf(value);
        }
        return null;
    }

    /// Every plan, oldest first by id.
    pub fn itemViews(self: *const Runtime, buffer: []ItemView) []ItemView {
        var count: usize = 0;
        for (self.store.items) |*entry| {
            const value = &(entry.* orelse continue);
            if (count == buffer.len) break;
            buffer[count] = viewOf(value);
            count += 1;
        }
        const views = buffer[0..count];
        std.mem.sort(ItemView, views, {}, struct {
            fn less(_: void, left: ItemView, right: ItemView) bool {
                return left.id < right.id;
            }
        }.less);
        return views;
    }

    /// How many plans the Store keeps at most.
    pub fn capacity(self: *const Runtime) usize {
        return self.store.items.len;
    }

    fn viewOf(value: *const state.Item) ItemView {
        return .{
            .id = value.id,
            .epoch = value.epoch,
            .title = value.title,
            .input = value.input.value,
            .recurrence = value.recurrence,
            .timezone = switch (value.recurrence) {
                .calendar => |rule| rule.timezone,
                else => value.created_timezone,
            },
            .enabled = value.enabled,
            .health = value.health,
            .failure_reason = value.failure_reason,
            .next_run_at_unix_seconds = value.next_run_at_unix_seconds,
            .permission_profile = value.permission_profile,
            .binding = value.bindingView(),
        };
    }

    fn validateManual(self: *Runtime, id: u64, expected_epoch: u64) Error!void {
        const item = self.store.find(id) orelse return error.UnknownScheduledTask;
        if (expected_epoch == 0 or item.epoch != expected_epoch)
            return error.ScheduledTaskEpochMismatch;
        if (item.health == .needs_attention)
            return error.ScheduledTaskNeedsAttention;
    }

    fn dueNow(
        self: *Runtime,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) ?Trigger {
        if (!self.background_available or self.persistence_health != .ready or !binding.available) {
            self.cancelTimer();
            return null;
        }
        const current = self.timer.now() orelse return null;
        const item = self.earliestReady(binding) orelse return null;
        if (timerDueAt(item) > current) {
            _ = self.rearmNoFail(binding, redaction);
            return null;
        }
        return .{
            .id = item.id,
            .planned_at_unix_seconds = (item.recurrence.lastAtOrBefore(current) catch return null) orelse return null,
            .triggered_at_unix_seconds = current,
            .source = .timer,
            .catch_up = .{ .recurrence = item.recurrence, .first_due = item.next_run_at_unix_seconds.? },
        };
    }

    fn beginOccurrence(
        self: *Runtime,
        id: u64,
        planned_at: u64,
        triggered_at: u64,
        source: OccurrenceSource,
        catalog_generation: u64,
        redaction: Redaction,
    ) Error!Claim {
        _ = self.store.find(id) orelse return error.UnknownScheduledTask;
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        try candidate.claim(candidate.find(id).?, planned_at, triggered_at, source);
        _ = redactStore(&candidate, redaction, "");
        const candidate_item = candidate.find(id).?;
        const title = try self.allocator.dupe(u8, candidate_item.title);
        errdefer self.allocator.free(title);
        const input = try self.allocator.dupe(u8, candidate_item.input.borrowed());
        errdefer self.allocator.free(input);
        const current_binding = candidate_item.bindingView();
        const source_id = try self.allocator.dupe(
            u8,
            current_binding.model_ref.source_id,
        );
        errdefer self.allocator.free(source_id);
        const model_id = try self.allocator.dupe(
            u8,
            current_binding.model_ref.model_id,
        );
        errdefer self.allocator.free(model_id);
        // Reserve the external-result state before committing the claim.
        // No allocation failure may leave a claim that was never launched.
        var completion = try candidate.clone(self.allocator);
        errdefer completion.deinit();
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        return .{
            .allocator = self.allocator,
            .id = id,
            .planned_at_unix_seconds = planned_at,
            .source = source,
            .title = title,
            .input = input,
            .source_id = source_id,
            .model_id = model_id,
            .source_generation = current_binding.source_generation,
            .catalog_generation = catalog_generation,
            .protocol = current_binding.protocol,
            .reasoning_effort = current_binding.reasoning_effort orelse .unset,
            .permission_profile = candidate_item.permission_profile,
            .completion = completion,
        };
    }

    fn activeTaskId(self: *Runtime, id: u64, tasks: TaskEffects) Error!u64 {
        const item = self.store.find(id) orelse return error.UnknownScheduledTask;
        var index = item.occurrence_count;
        while (index != 0) {
            index -= 1;
            const occurrence = item.occurrence_history[index];
            if (occurrence.task_id != 0 and tasks.hasActive(occurrence.task_id))
                return occurrence.task_id;
        }
        return 0;
    }

    fn stopForOccurrenceCapacity(self: *Runtime, id: u64, redaction: Redaction) void {
        self.cancelTimer();
        var candidate = self.store.clone(self.allocator) catch {
            self.setPersistenceHealth(.write_failed, .internal);
            self.changed = true;
            return;
        };
        var owned = true;
        defer if (owned) candidate.deinit();
        candidate.markNeedsAttention(candidate.find(id) orelse return, .capacity_reached, .internal);
        self.commitCandidate(&candidate, redaction) catch {
            if (self.persistence_health == .ready) {
                self.setPersistenceHealth(.write_failed, .internal);
                self.changed = true;
            }
            return;
        };
        self.replace(&candidate);
        owned = false;
    }

    fn retainExternalResult(
        self: *Runtime,
        candidate: *state.Store,
        redaction: Redaction,
    ) bool {
        var committed = true;
        self.commitCandidate(candidate, redaction) catch {
            committed = false;
            // The Task effect has already happened and cannot be rolled back.
            // Retain its identity in memory while persistence health keeps all
            // further automatic triggers fail closed.
            if (self.persistence_health == .ready) {
                self.setPersistenceHealth(.write_failed, .internal);
                self.changed = true;
            }
            self.cancelTimer();
        };
        self.replace(candidate);
        return committed;
    }

    /// Prevent a successor from replacing the terminal observed for this occurrence.
    pub fn hasPendingSubmittedOccurrence(self: *const Runtime, task_id: u64) bool {
        for (self.store.items) |entry| {
            const item = entry orelse continue;
            for (item.occurrences()) |occurrence| {
                if (occurrence.task_id == task_id and occurrence.result == .submitted and !occurrence.notification_sent) return true;
            }
        }
        return false;
    }

    /// Whether a scheduled task owns the terminal announcement for this Task.
    /// Its own occurrence notification already names the schedule and opens
    /// the Task, so the same Run must not also be announced as a plain Run.
    /// Occurrence history is bounded: once a Task's occurrence ages out, a
    /// later Run of that Task is the user's own work and is announced again.
    pub fn ownsTerminalNotification(self: *const Runtime, task_id: u64) bool {
        if (task_id == 0) return false;
        for (self.store.items) |entry| {
            const item = entry orelse continue;
            for (item.occurrences()) |occurrence|
                if (occurrence.task_id == task_id) return true;
        }
        return false;
    }

    /// The highest Task number an occurrence record names, 0 for none, or
    /// null while the stored records could not be read.
    pub fn highestOccurrenceTaskId(self: *const Runtime) ?u64 {
        switch (self.persistence_health) {
            .ready, .unavailable => {},
            else => return null,
        }
        var highest: u64 = 0;
        for (self.store.items) |entry| {
            const item = entry orelse continue;
            for (item.occurrences()) |occurrence| highest = @max(highest, occurrence.task_id);
        }
        return highest;
    }

    pub const ContinuationConfirmation = enum { confirmed, pending, failed };

    /// Observe after reconciliation, for a continuation already gated by an occurrence.
    pub fn continuationConfirmation(self: *const Runtime, task_id: u64) ContinuationConfirmation {
        if (self.persistence_health != .ready) return .failed;
        if (!self.hasPendingSubmittedOccurrence(task_id)) return .confirmed;
        return if (self.completion_confirmation_failed_task == task_id) .failed else .pending;
    }

    fn nextCompletionResolution(
        self: *Runtime,
        tasks: TaskEffects,
    ) ?CompletionResolution {
        for (self.store.items) |*entry| {
            const item = &(entry.* orelse continue);
            for (item.occurrences()) |occurrence| {
                if (occurrence.result != .submitted or occurrence.task_id == 0 or
                    occurrence.notification_sent) continue;
                const pending: PendingCompletion = .{
                    .scheduled_task_id = item.id,
                    .planned_at_unix_seconds = occurrence.planned_at_unix_seconds,
                    .source = occurrence.source,
                    .task_id = occurrence.task_id,
                };
                switch (tasks.observe(occurrence.task_id)) {
                    .pending => continue,
                    .unavailable => return .{
                        .pending = pending,
                        .outcome = .unavailable,
                    },
                    .terminal => |terminal| return .{
                        .pending = pending,
                        .outcome = terminal.outcome,
                        .unapproved_steps = terminal.unapproved_steps,
                    },
                }
            }
        }
        return null;
    }

    fn finishCompletionNoFail(
        self: *Runtime,
        resolution: CompletionResolution,
        redaction: Redaction,
    ) bool {
        const pending = resolution.pending;
        var candidate = self.store.clone(self.allocator) catch return false;
        var owned = true;
        defer if (owned) candidate.deinit();
        candidate.finalizeOccurrenceTask(
            candidate.find(pending.scheduled_task_id) orelse return false,
            pending.planned_at_unix_seconds,
            pending.source,
            pending.task_id,
            resolution.outcome,
        ) catch return false;
        self.commitCandidate(&candidate, redaction) catch return false;
        self.replace(&candidate);
        owned = false;
        if (resolution.outcome == .unavailable) return true;
        const committed = self.store.find(pending.scheduled_task_id) orelse return true;
        _ = self.notifier.notify(.{
            .scheduled_task_id = committed.id,
            .task_id = pending.task_id,
            .title = committed.title,
            .kind = if (resolution.outcome != .completed)
                .failed
            else if (resolution.unapproved_steps)
                .completed_unapproved
            else
                .completed,
        });
        return true;
    }

    fn triggerOccurrence(
        self: *Runtime,
        trigger: Trigger,
        authority: ExecutionBinding,
        tasks: TaskEffects,
        redaction: Redaction,
    ) TriggerError!bool {
        std.debug.assert(self.pending_launch == null);
        const id = trigger.id;
        const source = trigger.source;
        const planned_at_unix_seconds = trigger.planned_at_unix_seconds;
        const triggered_at_unix_seconds = trigger.triggered_at_unix_seconds;
        const blocking_task_id = try self.activeTaskId(id, tasks);
        const item = self.store.find(id) orelse return error.UnknownScheduledTask;
        var catalog_generation: u64 = 0;
        if (blocking_task_id == 0) {
            const binding = item.bindingView();
            const admission = authority.admit(binding);
            switch (admission) {
                .run => |generation| catalog_generation = generation,
                // Deferral leaves the durable occurrence cursor at this due point.
                .wait, .catalog_loading, .hold => {
                    self.recordDeferral(item, admission.deferredReason().?, triggered_at_unix_seconds);
                    if (source == .timer)
                        item.preflight_retry_at_unix_seconds = triggered_at_unix_seconds +| preflight_retry_seconds;
                    return error.ScheduledTaskBindingWaiting;
                },
                .skip, .stop => {
                    // A paused or finished plan has no timer of its own to
                    // stop: run by hand it is only reported.
                    item.deferral = null;
                    const origin: log.Origin = if (admission == .stop) .user else .external_service;
                    if (item.enabled and item.health == .ready) {
                        // A skip cannot end the plan. Stop without spending its only run.
                        const point = if (source == .timer) triggered_at_unix_seconds else item.next_run_at_unix_seconds.?;
                        if (admission == .stop or (try item.recurrence.firstStrictlyAfter(point)) == null) {
                            _ = try self.stopUnspent(trigger, origin, redaction);
                            return false;
                        }
                    }
                    // A manual run never moves the plan; the due point
                    // records its own skip.
                    if (source == .manual) {
                        trigger.record(self.log_sink, .rejected, .execution_changed, 0, origin);
                        return error.ScheduledTaskBindingGone;
                    }
                    _ = try self.skipOccurrence(trigger, 0, redaction);
                    return false;
                },
            }
            // Control resolves the complete source authority before the
            // durable claim. No credential or live capability enters Schedule.
            switch (tasks.preflight_fn(tasks.context, .{
                .source = source,
                .title = item.title,
                .input = item.input.borrowed(),
                .model_ref = binding.model_ref,
                .source_generation = binding.source_generation,
                .catalog_generation = catalog_generation,
                .protocol = binding.protocol,
                .reasoning_effort = binding.reasoning_effort orelse .unset,
                .permission_profile = item.permission_profile,
            })) {
                .ready => {},
                .wait => {
                    self.recordDeferral(item, .task_history, triggered_at_unix_seconds);
                    return error.ScheduleAdmissionWaiting;
                },
                .retry => |retry| {
                    self.recordDeferral(item, .preflight_retry, triggered_at_unix_seconds);
                    item.preflight_retry_at_unix_seconds = triggered_at_unix_seconds +| preflight_retry_seconds;
                    return switch (retry) {
                        .unavailable => error.ScheduledTaskPreflightUnavailable,
                        .execution_changed => error.ScheduledTaskExecutionChanged,
                    };
                },
                .out_of_memory => {
                    item.deferral = null;
                    trigger.record(self.log_sink, .rejected, .task_start_failed, 0, .internal);
                    item.preflight_retry_at_unix_seconds = null;
                    return error.OutOfMemory;
                },
            }
        } else {
            if (source != .timer) {
                trigger.record(self.log_sink, .rejected, .previous_task_running, blocking_task_id, .user);
                return error.PreviousTaskActive;
            }
            // The previous occurrence's Run waits on an approval nobody may
            // answer: that step is denied, and this point waits for the Run
            // to end instead of being skipped. Schedule only registers the
            // fact; the Task ends the wait in its own next pass. A later
            // retry keeps waiting only while that same occurrence's Run is
            // still the one going: once a Run the user started in the Task
            // blocks, the point is skipped as before.
            const own_run = tasks.unattendedRun(blocking_task_id);
            if (!own_run) item.successor_of_task_id = 0;
            if (own_run and (item.successor_of_task_id == blocking_task_id or tasks.awaitingApproval(blocking_task_id))) {
                // Registered on every retry: the Task treats it as one fact,
                // and a registration that was lost is made again.
                tasks.successorDue(blocking_task_id);
                item.successor_of_task_id = blocking_task_id;
                self.recordDeferral(item, .previous_task_running, triggered_at_unix_seconds);
                item.preflight_retry_at_unix_seconds = triggered_at_unix_seconds +| preflight_retry_seconds;
                return error.PreviousTaskActive;
            }
            // A skip may never end a plan: a one-time plan's only run waits
            // for the one still going instead.
            if ((try item.recurrence.firstStrictlyAfter(triggered_at_unix_seconds)) == null) {
                self.recordDeferral(item, .previous_task_running, triggered_at_unix_seconds);
                item.preflight_retry_at_unix_seconds = triggered_at_unix_seconds +| preflight_retry_seconds;
                return error.PreviousTaskActive;
            }
        }
        item.deferral = null;
        item.preflight_retry_at_unix_seconds = null;
        item.successor_of_task_id = 0;
        // No run of a plan overlaps another: this due point is skipped.
        if (blocking_task_id != 0) {
            _ = try self.skipOccurrence(trigger, blocking_task_id, redaction);
            return false;
        }
        const claim = self.beginOccurrence(
            id,
            planned_at_unix_seconds,
            triggered_at_unix_seconds,
            source,
            catalog_generation,
            redaction,
        ) catch |err| {
            trigger.recordHistoryFailure(self.log_sink, err);
            return err;
        };
        // Registered, not launched: Product Control launches it once this
        // call has returned, outside this transaction, and settles back.
        self.pending_launch = .{ .claim = claim, .trigger = trigger };
        return true;
    }

    /// Stops the definition for the user to edit without spending the due
    /// point it was judged at: its source is gone for good, or skipping would
    /// have ended it.
    fn stopUnspent(self: *Runtime, trigger: Trigger, origin: log.Origin, redaction: Redaction) Error!u64 {
        const id = trigger.id;
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        candidate.markNeedsAttention(candidate.find(id).?, .execution_changed, origin);
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        _ = self.notifier.notify(.{
            .scheduled_task_id = id,
            .title = self.store.find(id).?.title,
            .kind = .needs_attention,
        });
        // A timer wake goes on for every other definition; a manual request
        // reports why nothing started.
        trigger.record(self.log_sink, .rejected, .execution_changed, 0, origin);
        return if (trigger.source == .timer) 0 else error.ScheduledTaskBindingGone;
    }

    /// Records a skipped due point and moves the plan on, which stays enabled:
    /// the previous run of this plan is still active (`blocking_task_id`), or
    /// its model is gone (0). A gone model is announced only at the first of
    /// consecutive skips, so the latest occurrence is read before this one
    /// replaces it.
    fn skipOccurrence(
        self: *Runtime,
        trigger: Trigger,
        blocking_task_id: u64,
        redaction: Redaction,
    ) Error!u64 {
        errdefer |err| trigger.recordHistoryFailure(self.log_sink, err);
        const id = trigger.id;
        const model_gone = blocking_task_id == 0;
        const repeated = model_gone and if (self.store.find(id).?.last_occurrence) |last|
            last.result == .skipped and last.reason == .execution_changed
        else
            false;
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        const item = candidate.find(id).?;
        item.preflight_retry_at_unix_seconds = null;
        if (model_gone)
            try candidate.markModelSkipped(item, trigger.planned_at_unix_seconds, trigger.triggered_at_unix_seconds)
        else
            try candidate.markSkipped(item, trigger.planned_at_unix_seconds, trigger.triggered_at_unix_seconds, blocking_task_id);
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        const reason: FailureReason = if (model_gone) .execution_changed else .previous_task_running;
        trigger.record(self.log_sink, .skipped, reason, blocking_task_id, reason.origin());
        if (!repeated) _ = self.notifier.notify(.{
            .scheduled_task_id = id,
            .task_id = blocking_task_id,
            .title = self.store.find(id).?.title,
            .kind = if (model_gone) .model_unavailable else .skipped,
        });
        return blocking_task_id;
    }

    fn reconcileCompletionNoFail(
        self: *Runtime,
        tasks: TaskEffects,
        redaction: Redaction,
    ) bool {
        var changed = false;
        while (self.nextCompletionResolution(tasks)) |resolution| {
            if (!self.finishCompletionNoFail(resolution, redaction)) {
                self.completion_confirmation_failed_task = resolution.pending.task_id;
                break;
            }
            changed = true;
        }
        return changed;
    }

    fn reconcileWorkspaceNoFail(
        self: *Runtime,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) bool {
        // Timer admission can change without any durable definition changing.
        defer _ = self.rearmNoFail(binding, redaction);
        if (self.persistence_health != .ready) return false;
        var candidate = self.store.clone(self.allocator) catch return false;
        var owned = true;
        defer if (owned) candidate.deinit();
        if (!reconcileWorkspaceInStore(&candidate, binding)) return false;
        self.commitCandidate(&candidate, redaction) catch return false;
        self.replace(&candidate);
        owned = false;
        return true;
    }

    /// Settles once, before anything else is judged, what an earlier process
    /// claimed and never launched.
    pub fn settleInterruptedNoFail(self: *Runtime, redaction: Redaction) bool {
        if (self.interrupted_settled) return false;
        self.interrupted_settled = true;
        if (self.persistence_health != .ready) return false;
        const interrupted = for (self.store.items) |entry| {
            const item = entry orelse continue;
            for (item.occurrences()) |occurrence| {
                if (occurrence.result == .claimed) break;
            } else continue;
            break true;
        } else false;
        if (!interrupted) return false;
        var candidate = self.store.clone(self.allocator) catch {
            self.setPersistenceHealth(.write_failed, .internal);
            self.changed = true;
            return false;
        };
        var owned = true;
        defer if (owned) candidate.deinit();
        if (!candidate.interruptClaimedOccurrences()) return false;
        self.commitCandidate(&candidate, redaction) catch {
            if (self.persistence_health == .ready) {
                self.setPersistenceHealth(.write_failed, .internal);
                self.changed = true;
            }
            return false;
        };
        self.replace(&candidate);
        owned = false;
        return true;
    }

    /// What a Task acquires was durably scrubbed before admission, an Account
    /// token was stored nowhere before it was issued, and every later Schedule
    /// write scans live owners. A clean store needs no new I/O;
    /// a dirty store must commit before its last protecting owner can leave.
    pub fn prepareCredentialRelease(self: *Runtime, credential: []const u8, redaction: Redaction) bool {
        if (!self.containsCredential(credential)) return true;
        _ = self.prepareCredentialRedaction(credential, redaction) catch return false;
        return true;
    }

    fn containsCredential(self: *const Runtime, credential: []const u8) bool {
        if (credential.len == 0) return false;
        return for (self.store.items) |entry| {
            const item = entry orelse continue;
            if (std.mem.indexOf(u8, item.title, credential) != null or
                std.mem.indexOf(u8, item.input.borrowed(), credential) != null or
                std.mem.indexOf(u8, item.bindingView().model_ref.model_id, credential) != null) break true;
        } else false;
    }

    pub fn prepareCredentialRedaction(
        self: *Runtime,
        additional_credential: []const u8,
        redaction: Redaction,
    ) Error!bool {
        // Only a matching durable text creates a Schedule dependency. An
        // unrelated broken store must not gate Task creation or renewal.
        if (!self.containsCredential(additional_credential)) return false;
        if (self.persistence.enabled) switch (self.persistence_health) {
            .ready => {},
            .outcome_unknown => return error.ScheduledTaskPersistenceOutcomeUnknown,
            else => return error.ScheduledTaskPersistenceUnavailable,
        };
        var candidate = try self.store.clone(self.allocator);
        var owned = true;
        defer if (owned) candidate.deinit();
        if (!redactStore(&candidate, redaction, additional_credential)) return false;
        try self.commitCandidate(&candidate, redaction);
        self.replace(&candidate);
        owned = false;
        return true;
    }

    /// Defense-in-depth scrub for a credential whose final owned copy is
    /// about to leave Product Control. Durable mutations use
    /// `prepareCredentialRedaction`; this method only repairs the live
    /// projection after the durable gate has already succeeded.
    pub fn redactInMemoryNoFail(
        self: *Runtime,
        additional_credential: []const u8,
        redaction: Redaction,
    ) bool {
        return redactStore(&self.store, redaction, additional_credential);
    }

    fn recordDeferral(self: *Runtime, item: *state.Item, reason: state.Deferral.Reason, now_s: u64) void {
        const sink = self.log_sink orelse return;
        const previous = item.deferral orelse state.Deferral{ .reason = reason, .since = now_s };
        // A manual attempt can be deferred before the pending timer point.
        const since = if (previous.reported_level == null) @min(previous.since, now_s) else previous.since;
        const duration = now_s -| since;
        const level: log.Level = if (previous.reported_level == .warn or duration > std.time.s_per_hour) .warn else .info;
        if (previous.reason == reason and previous.reported_level == level) return;
        item.deferral = .{ .reason = reason, .since = since, .reported_level = level };
        sink.record(level, .@"schedule.deferred", .{ .schedule_id = item.id, .admission = reason, .deferred_s = duration });
    }

    // Held definitions have no timer of their own. On an existing wake,
    // observe exclusion or release even when every definition is held.
    fn observeHold(self: *Runtime, item: *state.Item, admission: Admission) void {
        if (self.log_sink == null) return;
        if (admission == .hold) {
            const now_s = self.timer.now() orelse return;
            const due = item.next_run_at_unix_seconds.?;
            const reason = admission.deferredReason().?;
            if (now_s < due) {
                if (item.deferral == null or item.deferral.?.reported_level == null)
                    item.deferral = .{ .reason = reason, .since = due };
                return;
            }
            self.recordDeferral(item, reason, now_s);
            return;
        }
        const previous = item.deferral orelse return;
        if (previous.reason != .signed_out and previous.reason != .other_account) return;
        const now_s = self.timer.now() orelse return;
        if (previous.reported_level == null and now_s <= previous.since) {
            item.deferral = null;
            return;
        }
        if (admission.deferredReason()) |reason| {
            self.recordDeferral(item, reason, now_s);
        } else {
            self.recordDeferral(item, previous.reason, now_s);
            item.deferral = null;
        }
    }

    fn timerDueAt(item: *const state.Item) u64 {
        return @max(item.next_run_at_unix_seconds.?, item.preflight_retry_at_unix_seconds orelse 0);
    }

    /// Everything due is judged when it is due, except what holds: that
    /// changes only with the Account, whose commits rearm.
    fn earliestReady(self: *Runtime, authority: ExecutionBinding) ?*state.Item {
        var earliest: ?*state.Item = null;
        for (self.store.items) |*entry| {
            const item = if (entry.*) |*value| value else continue;
            if (!item.enabled or item.health != .ready or item.next_run_at_unix_seconds == null or
                item.waiting_for_task_history) continue;
            const admission = authority.admit(item.bindingView());
            self.observeHold(item, admission);
            if (admission == .hold) continue;
            if (earliest == null or timerDueAt(item) < timerDueAt(earliest.?)) earliest = item;
        }
        return earliest;
    }

    /// Sets the alarm for the earliest time something is due. Once that time
    /// is past, the alarm set for it stays as it is: every lifecycle pass
    /// comes here, and setting it again would put it off for as long as passes
    /// keep coming. Until then it is set again, since one that stood still
    /// while the computer slept would ring late.
    pub fn rearmNoFail(
        self: *Runtime,
        binding: ExecutionBinding,
        redaction: Redaction,
    ) bool {
        const can_run = self.background_available and self.persistence_health == .ready and binding.available;
        const item = (if (can_run) self.earliestReady(binding) else null) orelse {
            self.cancelTimer();
            return false;
        };
        const due = timerDueAt(item);
        const current = self.timer.now() orelse 0;
        if (self.alarm) |alarm| if (alarm.due == due and due <= current) return false;
        self.cancelTimer();
        if (self.timer.armAt(due)) {
            self.alarm = .{ .due = due, .rings_at = @max(due, current +| 1) };
            return false;
        }
        var candidate = self.store.clone(self.allocator) catch return false;
        var owned = true;
        defer if (owned) candidate.deinit();
        candidate.markNeedsAttention(candidate.find(item.id) orelse return false, .timer_unavailable, .unknown);
        self.commitCandidate(&candidate, redaction) catch return false;
        self.replace(&candidate);
        owned = false;
        return true;
    }

    /// Publishes each definition with what `binding` says of it now, so the
    /// Renderer shows the same judgment the timer acts on. Each occurrence's
    /// Task cause is read from `tasks` now; the store keeps none.
    pub fn writeProjection(
        self: *const Runtime,
        writer: *std.Io.Writer,
        text: TextProjection,
        binding: ExecutionBinding,
        tasks: TaskEffects,
    ) ViewError!void {
        return view.writeProjection(writer, &self.store, text, .{ .context = &binding, .admission_fn = projectedAdmission, .effort_fn = projectedEffort }, .{ .context = &tasks, .facts_fn = projectedTaskFacts });
    }

    /// When each plan whose latest occurrence's Task may still be running is
    /// due again: the latest an unattended wait of that Task can last. Only
    /// plans Schedule would really fire then: none while the timer is off
    /// (no background wake, persistence not ready, no execution binding), or
    /// for a plan held by its Account.
    pub const TaskDue = struct { task_id: u64, due_unix_seconds: u64 };

    pub fn taskDues(self: *const Runtime, binding: ExecutionBinding, out: []TaskDue) []TaskDue {
        if (!self.background_available or self.persistence_health != .ready or !binding.available)
            return out[0..0];
        var count: usize = 0;
        for (self.store.items) |*entry| {
            const item = &(entry.* orelse continue);
            if (!item.enabled or item.health != .ready) continue;
            if (binding.admit(item.bindingView()) == .hold) continue;
            const due = item.next_run_at_unix_seconds orelse continue;
            const latest = item.last_occurrence orelse continue;
            if (latest.result != .submitted or latest.task_id == 0 or latest.task_outcome != null) continue;
            if (count == out.len) break;
            out[count] = .{ .task_id = latest.task_id, .due_unix_seconds = due };
            count += 1;
        }
        return out[0..count];
    }

    /// The Task's first Run: why it ended and whether a step went
    /// unapproved, while it still ended the way the occurrence recorded, or
    /// whether it waits on a person while it runs. A Task that is gone has
    /// nothing to say.
    fn projectedTaskFacts(context: ?*const anyopaque, task_id: u64, outcome: ?TaskOutcome) view.OccurrenceTaskFacts {
        const tasks: *const TaskEffects = @ptrCast(@alignCast(context.?));
        return switch (tasks.observe(task_id)) {
            .terminal => |terminal| if (outcome == terminal.outcome)
                .{ .cause = terminal.cause, .unapproved_steps = terminal.unapproved_steps }
            else
                .{},
            .pending => .{ .awaiting_approval = outcome == null and tasks.waitingOnUser(task_id) },
            .unavailable => .{},
        };
    }

    fn projectedEffort(context: ?*const anyopaque, bound: ModelBinding) ?state.ReasoningEffort {
        const binding: *const ExecutionBinding = @ptrCast(@alignCast(context.?));
        return binding.effort(bound);
    }

    fn projectedAdmission(context: ?*const anyopaque, bound: ModelBinding) view.Admission {
        const binding: *const ExecutionBinding = @ptrCast(@alignCast(context.?));
        return switch (binding.admit(bound)) {
            .run => .runnable,
            .wait, .catalog_loading => .waiting,
            .hold => |reason| switch (reason) {
                .signed_out => .signed_out,
                .other_account => .other_account,
            },
            .skip => .model_unavailable,
            .stop => .source_changed,
        };
    }

    fn commitCandidate(
        self: *Runtime,
        candidate: *state.Store,
        redaction: Redaction,
    ) Error!void {
        switch (self.persistence_health) {
            .ready => {},
            .outcome_unknown => return error.ScheduledTaskPersistenceOutcomeUnknown,
            else => return error.ScheduledTaskPersistenceUnavailable,
        }
        _ = redactStore(candidate, redaction, "");
        const output = try self.allocator.alloc(u8, persistence.max_store_bytes);
        defer self.allocator.free(output);
        const bytes = try persistence.encode(output, candidate);
        if (redaction.contains(bytes)) {
            self.setPersistenceHealth(.write_failed, .internal);
            self.changed = true;
            self.cancelTimer();
            return error.ScheduledTaskPersistenceFailed;
        }
        const outcome = self.persistence.commit(bytes);
        switch (outcome) {
            .committed => {},
            .failed, .environment_failed => {
                self.setPersistenceHealth(.write_failed, if (outcome == .environment_failed) .environment else .unknown);
                self.changed = true;
                self.cancelTimer();
                return error.ScheduledTaskPersistenceFailed;
            },
            .outcome_unknown => {
                self.setPersistenceHealth(.outcome_unknown, .unknown);
                self.changed = true;
                self.cancelTimer();
                return error.ScheduledTaskPersistenceOutcomeUnknown;
            },
        }
    }

    fn replace(self: *Runtime, candidate: *state.Store) void {
        self.store.deinit();
        self.store = candidate.*;
        for (self.store.items) |*entry| {
            const item = if (entry.*) |*value| value else continue;
            const origin = item.pending_attention orelse continue;
            if (self.log_sink) |sink| sink.record(.@"error", .@"schedule.needs_attention", .{
                .schedule_id = item.id,
                .reason = item.failure_reason.?,
                .origin = origin,
            });
            item.pending_attention = null;
        }
        candidate.* = undefined;
        self.changed = true;
    }
};

pub const testing = if (builtin.is_test) struct {
    pub const max_store_bytes = persistence.max_store_bytes;
    pub const Item = struct {
        id: u64,
        epoch: u64,
        title: []const u8,
        title_redacted: bool,
        input: []const u8,
        binding: state.Binding,
        enabled: bool,
        health: Health,
        failure_reason: ?FailureReason,
        next_run_at_unix_seconds: ?u64,
        last_occurrence: ?Occurrence,
    };

    pub fn configure(
        runtime: *Runtime,
        timer: Timer,
        persistence_capability: Persistence,
        persistence_health: PersistenceHealth,
    ) void {
        runtime.timer = timer;
        runtime.alarm = null;
        runtime.persistence = persistence_capability;
        runtime.persistence_health = persistence_health;
    }

    pub fn setPersistenceHealth(
        runtime: *Runtime,
        health: PersistenceHealth,
    ) void {
        runtime.persistence_health = health;
    }

    pub fn item(runtime: *Runtime, id: u64) ?Item {
        const stored = runtime.store.find(id) orelse return null;
        return .{
            .id = stored.id,
            .epoch = stored.epoch,
            .title = stored.title,
            .title_redacted = stored.title_redacted,
            .input = stored.input.borrowed(),
            .binding = stored.bindingView(),
            .enabled = stored.enabled,
            .health = stored.health,
            .failure_reason = stored.failure_reason,
            .next_run_at_unix_seconds = stored.next_run_at_unix_seconds,
            .last_occurrence = stored.last_occurrence,
        };
    }
} else struct {};

fn redactStore(
    store: *state.Store,
    redaction: Redaction,
    additional_credential: []const u8,
) bool {
    var changed = false;
    for (store.items) |*entry| {
        const item = &(entry.* orelse continue);
        changed = redaction.redact(item, additional_credential) or changed;
    }
    return changed;
}

/// Stops one enabled definition whose bound source identity can never come
/// back. Models and Account observations never reach here; only a due time,
/// a manual run or a user's command that names it does.
fn stopGoneBinding(
    store: *state.Store,
    item: *state.Item,
    binding: ExecutionBinding,
) bool {
    // A temporarily unavailable execution authority is an admission fact,
    // not a durable change to this schedule's captured binding.
    if (!binding.available or !item.enabled or item.health != .ready) return false;
    if (binding.admit(item.bindingView()) != .stop) return false;
    store.markNeedsAttention(item, .execution_changed, .user);
    return true;
}

fn reconcileWorkspaceInStore(
    store: *state.Store,
    binding: ExecutionBinding,
) bool {
    if (!binding.available or binding.automatic_workspace_available) return false;
    var changed = false;
    for (store.items) |*entry| {
        const item = &(entry.* orelse continue);
        if (!item.enabled or item.health != .ready) continue;
        store.markNeedsAttention(item, .workspace_unavailable, .environment);
        changed = true;
    }
    return changed;
}

const TestEffects = struct {
    now: u64 = 100,
    restored_bytes: ?[]const u8 = null,
    commit_result: PersistenceCommit = .committed,
    fail_commit_at: ?usize = null,
    set_aside_error: ?anyerror = null,
    commits: usize = 0,
    set_asides: usize = 0,
    notifications: usize = 0,
    notification_kind: ?NotificationKind = null,
    notification_task_id: u64 = 0,
    armed_at: ?u64 = null,
    durable_storage: ?[]u8 = null,
    durable_len: usize = 0,
    unknown_landed: bool = false,

    fn clock(context: ?*anyopaque) ?u64 {
        const self: *TestEffects = @ptrCast(@alignCast(context.?));
        return self.now;
    }

    fn arm(context: ?*anyopaque, at: u64) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.armed_at = at;
        return true;
    }

    fn cancel(context: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.armed_at = null;
    }

    fn commit(context: ?*anyopaque, bytes: []const u8) PersistenceCommit {
        const self: *TestEffects = @ptrCast(@alignCast(context.?));
        self.commits += 1;
        if (self.fail_commit_at == self.commits) return .failed;
        if (self.commit_result == .committed or
            (self.commit_result == .outcome_unknown and self.unknown_landed))
        {
            if (self.durable_storage) |storage| {
                std.debug.assert(bytes.len <= storage.len);
                @memcpy(storage[0..bytes.len], bytes);
                self.durable_len = bytes.len;
            }
        }
        return self.commit_result;
    }

    fn setAside(context: ?*anyopaque, _: anyerror) anyerror!void {
        const self: *TestEffects = @ptrCast(@alignCast(context.?));
        self.set_asides += 1;
        if (self.set_aside_error) |err| return err;
    }

    fn timer(self: *TestEffects) Timer {
        return .{
            .context = self,
            .enabled = true,
            .now_unix_seconds = clock,
            .arm = arm,
            .cancel = cancel,
        };
    }

    fn persistence(self: *TestEffects) Persistence {
        return .{
            .context = self,
            .enabled = true,
            .restored_bytes = self.restored_bytes,
            .commit_fn = commit,
            .set_aside_fn = setAside,
        };
    }

    fn notify(context: ?*anyopaque, notification: Notification) bool {
        const self: *TestEffects = @ptrCast(@alignCast(context.?));
        self.notifications += 1;
        self.notification_kind = notification.kind;
        self.notification_task_id = notification.task_id;
        return true;
    }

    fn notifier(self: *TestEffects) Notifier {
        return .{
            .context = self,
            .enabled = true,
            .notify_fn = notify,
        };
    }
};

const TestTasks = struct {
    launched_profile: ?PermissionProfile = null,
    /// The active Task's Run is still its occurrence's own Run.
    unattended_task_id: u64 = 0,
    /// The active Task's occurrence Run waits on an approval.
    awaiting_task_id: u64 = 0,
    waiting_on_user_task_id: u64 = 0,
    successor_due_ids: [8]u64 = undefined,
    successor_due_len: usize = 0,
    terminal: ?TaskTerminal = null,
    next_task_id: u64 = 42,
    unavailable_task_id: u64 = 0,
    terminal_task_id: u64 = 0,
    active_task_id: u64 = 0,
    preflight_error: ?PreflightRetry = null,
    preflight_result: TaskPreflight = .ready,
    preflight_blocked_title: ?[]const u8 = null,
    rejection: ?TestRejection = null,
    launch_effects: ?*TestEffects = null,
    launch_commit: PersistenceCommit = .committed,

    fn preflight(context: *anyopaque, input: TaskLaunch) TaskPreflight {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.preflight_blocked_title) |title|
            if (std.mem.eql(u8, title, input.title)) return .{ .retry = .unavailable };
        if (self.preflight_error) |retry| return .{ .retry = retry };
        return self.preflight_result;
    }

    fn hasActive(context: *anyopaque, id: u64) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.active_task_id != 0 and self.active_task_id == id;
    }

    /// The launch Product Control makes once the trigger has returned, and
    /// its settlement; the rejection's cause is what the launcher reports.
    fn launchPending(self: *TestTasks, runtime: *Runtime, binding: ExecutionBinding, redaction: Redaction) anyerror!u64 {
        const input = runtime.pendingLaunch().?;
        if (self.launch_effects) |value| value.commit_result = self.launch_commit;
        if (self.rejection) |failure| {
            runtime.settleLaunch(.{ .rejected = .{ .reason = failure.reason, .task_id = failure.task_id } }, binding, redaction);
            return failure.cause;
        }
        self.launched_profile = input.permission_profile;
        const task_id = self.next_task_id;
        self.next_task_id += 1;
        runtime.settleLaunch(.{ .submitted = task_id }, binding, redaction);
        return task_id;
    }

    fn observe(context: *anyopaque, task_id: u64) TaskObservation {
        const self: *TestTasks = @ptrCast(@alignCast(context));
        if (task_id == self.unavailable_task_id) return .unavailable;
        if (self.terminal) |terminal| {
            if (self.terminal_task_id == 0 or
                task_id == self.terminal_task_id)
                return .{ .terminal = terminal };
        }
        return .pending;
    }

    fn successorDueIds(self: *const TestTasks) []const u64 {
        return self.successor_due_ids[0..self.successor_due_len];
    }

    fn unattendedRun(context: *anyopaque, task_id: u64) bool {
        const self: *TestTasks = @ptrCast(@alignCast(context));
        return task_id != 0 and (self.unattended_task_id == task_id or self.awaiting_task_id == task_id);
    }

    fn awaitingApproval(context: *anyopaque, task_id: u64) bool {
        const self: *TestTasks = @ptrCast(@alignCast(context));
        return self.awaiting_task_id != 0 and self.awaiting_task_id == task_id;
    }

    fn waitingOnUser(context: *anyopaque, task_id: u64) bool {
        const self: *TestTasks = @ptrCast(@alignCast(context));
        return self.waiting_on_user_task_id != 0 and self.waiting_on_user_task_id == task_id;
    }

    fn successorDue(context: *anyopaque, task_id: u64) void {
        const self: *TestTasks = @ptrCast(@alignCast(context));
        self.successor_due_ids[self.successor_due_len] = task_id;
        self.successor_due_len += 1;
    }

    fn effects(self: *TestTasks) TaskEffects {
        return .{
            .context = self,
            .has_active_fn = hasActive,
            .preflight_fn = preflight,
            .observe_fn = observe,
            .unattended_run_fn = unattendedRun,
            .awaiting_approval_fn = awaitingApproval,
            .waiting_on_user_fn = waitingOnUser,
            .successor_due_fn = successorDue,
        };
    }
};

const TestRejection = struct {
    cause: anyerror,
    reason: FailureReason,
    task_id: u64,
};

/// Both steps of a manual trigger, as Product Control makes them: the claim,
/// then the launch and its settlement.
fn testRunNow(runtime: *Runtime, id: u64, expected_epoch: u64, binding: ExecutionBinding, redaction: Redaction, tasks: TaskEffects) anyerror!u64 {
    try runtime.runNow(id, expected_epoch, binding, redaction, tasks);
    const harness: *TestTasks = @ptrCast(@alignCast(tasks.context));
    return harness.launchPending(runtime, binding, redaction);
}

/// Both steps of a timed trigger; the launch's own failure is recorded, not
/// returned, as on the timer.
fn testOnTimer(runtime: *Runtime, binding: ExecutionBinding, redaction: Redaction, tasks: TaskEffects) void {
    if (!runtime.onTimer(binding, redaction, tasks)) return;
    const harness: *TestTasks = @ptrCast(@alignCast(tasks.context));
    _ = harness.launchPending(runtime, binding, redaction) catch {};
}

fn noRedaction(_: *anyopaque, _: MutableProjection, _: []const u8) bool {
    return false;
}

fn noCredential(_: *anyopaque, _: []const u8) bool {
    return false;
}

fn testRedaction(context: *anyopaque) Redaction {
    return .{
        .context = context,
        .redact_fn = noRedaction,
        .contains_fn = noCredential,
    };
}

fn validTestBinding(_: ?*const anyopaque, binding: ModelBinding) Admission {
    return if (binding.source_generation == 1 and binding.protocol == .anthropic_messages) .{ .run = 1 } else .stop;
}

fn invalidTestBinding(_: ?*const anyopaque, _: ModelBinding) Admission {
    return .stop;
}

fn testBinding() ExecutionBinding {
    return .{ .available = true, .automatic_workspace_available = true, .context = null, .admit_fn = validTestBinding };
}

/// One answer for every definition, or `.stop` for one named source.
const TestAdmission = struct {
    value: Admission = .{ .run = 1 },
    gone_source: ?[]const u8 = null,

    fn admit(context: ?*const anyopaque, bound: ModelBinding) Admission {
        const self: *const TestAdmission = @ptrCast(@alignCast(context.?));
        if (self.gone_source) |source| if (std.mem.eql(u8, bound.model_ref.source_id, source)) return .stop;
        return self.value;
    }

    fn binding(self: *const TestAdmission) ExecutionBinding {
        return .{ .available = true, .automatic_workspace_available = true, .context = self, .admit_fn = admit };
    }
};

fn testDefinition(title: []const u8, input: []const u8) Definition {
    return .{
        .title = title,
        .binding = .{
            .model_ref = .{ .source_id = "metask:test", .model_id = "model" },
            .source_generation = 1,
            .protocol = .anthropic_messages,
        },
        .permission_profile = .approval_required,
        .input = input,
        .recurrence = .{ .once = .{ .at_unix_seconds = 200 } },
    };
}

test "schedule logs the final outcome of timer and manual attempts with their actual task" {
    var records: log.testing.Records = .{};
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("private-log-sentinel", "Bearer sk-private-log-sentinel");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    records.count = 0;
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try records.expect(0, .@"schedule.occurrence", .info, .{
        .schedule_id = id,
        .source = "timer",
        .result = "submitted",
        .reason = null,
        .late_s = 0,
        .missed_points = 0,
        .task_id = 42,
    });
    tasks.active_task_id = 42;
    try std.testing.expectError(error.PreviousTaskActive, testRunNow(&runtime, id, try runtime.epoch(id), testBinding(), redaction, tasks.effects()));
    try records.expect(1, .@"schedule.occurrence", .@"error", .{
        .schedule_id = id,
        .source = "manual",
        .result = "rejected",
        .reason = "previous_task_running",
        .late_s = 0,
        .missed_points = 0,
        .task_id = 42,
        .origin = "user",
    });
    effects.now = 387; // Skip 260 and 320, then judge the point at 380.
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try records.expect(2, .@"schedule.occurrence", .warn, .{
        .schedule_id = id,
        .source = "timer",
        .result = "skipped",
        .reason = "previous_task_running",
        .late_s = 7,
        .missed_points = 2,
        .task_id = 42,
        .origin = "user",
    });
    tasks.active_task_id = 0;
    tasks.rejection = .{ .cause = error.WorkspaceUnavailable, .reason = .workspace_unavailable, .task_id = 43 };
    try std.testing.expectError(error.WorkspaceUnavailable, testRunNow(&runtime, id, try runtime.epoch(id), testBinding(), redaction, tasks.effects()));
    try records.expect(3, .@"schedule.occurrence", .@"error", .{
        .schedule_id = id,
        .source = "manual",
        .result = "rejected",
        .reason = "workspace_unavailable",
        .task_id = 43,
        .origin = "environment",
    });
    try records.expect(4, .@"schedule.needs_attention", .@"error", .{ .schedule_id = id, .reason = "workspace_unavailable", .origin = "environment" });
    try std.testing.expectEqual(5, records.count);
}

test "schedule logs one time completion only for the submitted timer run" {
    var records: log.testing.Records = .{};
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("private-log-sentinel", "private-log-sentinel"), testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    records.count = 0;
    _ = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    effects.now = 205;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try records.expect(0, .@"schedule.occurrence", .info, .{ .schedule_id = id, .source = "manual", .result = "submitted", .task_id = 42, .reason = null, .late_s = 0, .missed_points = 0 });
    try records.expect(1, .@"schedule.occurrence", .info, .{ .schedule_id = id, .source = "timer", .result = "submitted", .task_id = 43, .reason = null, .late_s = 5, .missed_points = 0 });
    try records.expect(2, .@"schedule.completed", .info, .{ .schedule_id = id });
    try std.testing.expectEqual(3, records.count);
}

test "schedule deferral logs span retries and reason changes and reset after submission" {
    var records: log.testing.Records = .{ .only = .@"schedule.deferred" };
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var admission: TestAdmission = .{ .value = .wait };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 2, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("private-log-sentinel", "secret private-log-sentinel");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, admission.binding(), redaction);
    _ = runtime.setBackgroundAvailable(true, admission.binding(), redaction);
    for (0..61) |minute| {
        effects.now = 200 + minute * 60;
        testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
        if (minute == 5) {
            var other = testDefinition("other", "other");
            other.recurrence = .{ .once = .{ .at_unix_seconds = 9000 } };
            _ = try runtime.create(other, admission.binding(), redaction);
        }
    }
    try records.expect(0, .@"schedule.deferred", .info, .{ .schedule_id = id, .admission = "wait", .deferred_s = 0 });
    try std.testing.expectEqual(1, records.count); // Exactly one hour.
    effects.now += 60;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    effects.now += 60;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    try records.expect(1, .@"schedule.deferred", .warn, .{ .schedule_id = id, .admission = "wait", .deferred_s = 3660 });
    admission.value = .catalog_loading;
    effects.now += 60;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    try records.expect(2, .@"schedule.deferred", .warn, .{ .schedule_id = id, .admission = "catalog_loading", .deferred_s = 3780 });
    admission.value = .{ .run = 1 };
    tasks.preflight_result = .{ .retry = .unavailable };
    effects.now += 60;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    try records.expect(3, .@"schedule.deferred", .warn, .{ .schedule_id = id, .admission = "preflight_retry", .deferred_s = 3840 });
    tasks.preflight_result = .ready;
    effects.now += 60;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    admission.value = .wait;
    effects.now += 60;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    try records.expect(4, .@"schedule.deferred", .info, .{ .schedule_id = id, .admission = "wait", .deferred_s = 0 });
    try std.testing.expectEqual(5, records.count);
}

test "held schedule logs account changes even when there is no timer callback" {
    var records: log.testing.Records = .{ .only = .@"schedule.deferred" };
    var effects: TestEffects = .{};
    var admission: TestAdmission = .{ .value = .{ .hold = .signed_out } };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("private-log-sentinel", "private-log-sentinel"), admission.binding(), redaction);
    effects.now = 200;
    _ = runtime.setBackgroundAvailable(true, admission.binding(), redaction);
    _ = runtime.refreshAdmissionNoFail(admission.binding(), redaction);
    try std.testing.expectEqual(null, effects.armed_at);
    effects.now += 5;
    admission.value = .{ .hold = .other_account };
    _ = runtime.refreshAdmissionNoFail(admission.binding(), redaction);
    effects.now += 3600;
    admission.value = .{ .run = 1 };
    _ = runtime.refreshAdmissionNoFail(admission.binding(), redaction);
    try records.expect(0, .@"schedule.deferred", .info, .{ .schedule_id = id, .admission = "signed_out", .deferred_s = 0 });
    try records.expect(1, .@"schedule.deferred", .info, .{ .schedule_id = id, .admission = "other_account", .deferred_s = 5 });
    try records.expect(2, .@"schedule.deferred", .warn, .{ .schedule_id = id, .admission = "other_account", .deferred_s = 3605 });
    try std.testing.expectEqual(3, records.count);
    try std.testing.expectEqual(@as(?u64, 200), effects.armed_at);
}

test "a hold that clears before the first due point is not a deferral" {
    var records: log.testing.Records = .{};
    var effects: TestEffects = .{ .now = 100 };
    var tasks: TestTasks = .{};
    var admission: TestAdmission = .{ .value = .{ .hold = .signed_out } };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const binding = admission.binding();
    var definition = testDefinition("private-log-sentinel", "private-log-sentinel");
    definition.recurrence = .{ .once = .{ .at_unix_seconds = 7200 } };
    const id = try runtime.create(definition, binding, redaction);
    records.count = 0;
    _ = runtime.setBackgroundAvailable(true, binding, redaction);
    effects.now = 3761;
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    effects.now = 4000;
    admission.value = .{ .run = 1 };
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    try std.testing.expectEqual(@as(?u64, 7200), effects.armed_at);
    try std.testing.expectEqual(@as(u64, 42), tasks.next_task_id);
    effects.now = 7200;
    testOnTimer(&runtime, binding, redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);

    try std.testing.expectEqual(2, records.count);
    try records.expect(0, .@"schedule.occurrence", .info, .{ .schedule_id = id, .source = "timer", .result = "submitted", .task_id = 42, .late_s = 0, .missed_points = 0 });
    try records.expect(1, .@"schedule.completed", .info, .{ .schedule_id = id });
}

test "a hold observed before the due point warns on the first overdue observation past one hour" {
    var records: log.testing.Records = .{};
    var effects: TestEffects = .{ .now = 100 };
    var tasks: TestTasks = .{};
    var admission: TestAdmission = .{ .value = .{ .hold = .signed_out } };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const binding = admission.binding();
    const id = try runtime.create(testDefinition("private-log-sentinel", "private-log-sentinel"), binding, redaction);
    records.count = 0;
    _ = runtime.setBackgroundAvailable(true, binding, redaction);
    try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
    try std.testing.expectEqual(0, records.count);

    effects.now = 4000; // The plan was due at t=200 and is still signed out.
    _ = runtime.reconcileNoFail(binding, redaction, tasks.effects());
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"schedule.deferred", .warn, .{ .schedule_id = id, .admission = "signed_out", .deferred_s = 3800 });
    effects.now = 4060;
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    try std.testing.expectEqual(1, records.count);

    effects.now = 4100;
    admission.value = .{ .run = 1 };
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    try std.testing.expectEqual(@as(?u64, 200), effects.armed_at);
    try std.testing.expectEqual(@as(u64, 42), tasks.next_task_id);
    testOnTimer(&runtime, binding, redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);

    try std.testing.expectEqual(3, records.count);
    try records.expect(1, .@"schedule.occurrence", .info, .{ .schedule_id = id, .source = "timer", .result = "submitted", .task_id = 42, .late_s = 3900, .missed_points = 0 });
    try records.expect(2, .@"schedule.completed", .info, .{ .schedule_id = id });
}

test "a new hold after a pre-due release starts at its own observation" {
    var records: log.testing.Records = .{ .only = .@"schedule.deferred" };
    var effects: TestEffects = .{ .now = 100 };
    var admission: TestAdmission = .{ .value = .{ .hold = .signed_out } };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const binding = admission.binding();
    const id = try runtime.create(testDefinition("private-log-sentinel", "private-log-sentinel"), binding, redaction);
    _ = runtime.setBackgroundAvailable(true, binding, redaction);
    effects.now = 150;
    admission.value = .{ .run = 1 };
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    try std.testing.expectEqual(0, records.count);
    effects.now = 4000;
    admission.value = .{ .hold = .signed_out };
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    try records.expect(0, .@"schedule.deferred", .info, .{ .schedule_id = id, .admission = "signed_out", .deferred_s = 0 });
    try std.testing.expectEqual(1, records.count);
}

test "capacity rejection has an occurrence and an attention event" {
    var records: log.testing.Records = .{};
    var effects: TestEffects = .{ .now = 100 };
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const binding = testBinding();
    const id = try runtime.create(testDefinition("private-log-sentinel", "private-log-sentinel"), binding, redaction);
    _ = runtime.setBackgroundAvailable(true, binding, redaction);
    const item = runtime.store.find(id).?;
    for (0..state.max_occurrence_history) |index| {
        const point = 101 + @as(u64, @intCast(index));
        try runtime.store.claim(item, point, point, .manual);
    }
    records.count = 0;
    effects.now = 207;
    testOnTimer(&runtime, binding, redaction, tasks.effects());
    try std.testing.expectEqual(FailureReason.capacity_reached, runtime.store.find(id).?.failure_reason.?);
    try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
    try std.testing.expectEqual(@as(u64, 42), tasks.next_task_id);

    try std.testing.expectEqual(2, records.count);
    try records.expect(0, .@"schedule.occurrence", .@"error", .{ .schedule_id = id, .source = "timer", .result = "rejected", .reason = "capacity_reached", .task_id = 0, .late_s = 7, .missed_points = 0, .origin = "internal" });
    try records.expect(1, .@"schedule.needs_attention", .@"error", .{ .schedule_id = id, .reason = "capacity_reached", .origin = "internal" });
}

test "startup logs a storage block only for a failed schedule store" {
    var records: log.testing.Records = .{};
    const limits: Limits = .{ .max_items = 1, .max_projection_bytes = 8192 };
    var unconfigured = try Runtime.init(std.testing.allocator, limits, .{ .log_sink = records.sink() });
    defer unconfigured.deinit();
    try std.testing.expectEqual(0, records.count);
    var failed = try Runtime.init(std.testing.allocator, limits, .{ .log_sink = records.sink(), .persistence = .{ .restore_error = error.AccessDenied } });
    defer failed.deinit();
    try records.expect(0, .@"schedule.persistence_blocked", .@"error", .{ .health = "read_failed", .origin = "environment" });
    try std.testing.expectEqual(1, records.count);
}

test "the highest Task number an occurrence names is known only from readable records" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    try std.testing.expectEqual(@as(?u64, 0), runtime.highestOccurrenceTaskId());
    const redaction = testRedaction(&effects);
    var definition = testDefinition("Daily brief", "Summarize current work");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    _ = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 42), runtime.highestOccurrenceTaskId());

    const limits: Limits = .{ .max_items = 1, .max_projection_bytes = 8192 };
    var unread = try Runtime.init(std.testing.allocator, limits, .{ .persistence = .{ .restore_error = error.AccessDenied } });
    defer unread.deinit();
    try std.testing.expectEqual(@as(?u64, null), unread.highestOccurrenceTaskId());
    var damaged: TestEffects = .{ .restored_bytes = "not-json", .set_aside_error = error.AccessDenied };
    var corrupt = try Runtime.init(std.testing.allocator, limits, .{ .persistence = damaged.persistence() });
    defer corrupt.deinit();
    try std.testing.expectEqual(@as(?u64, null), corrupt.highestOccurrenceTaskId());
}

test "failed attention commit reports only the storage block with its cause origin" {
    var records: log.testing.Records = .{};
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .log_sink = records.sink(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("private-log-sentinel", "private-log-sentinel"), testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    var binding = testBinding();
    binding.automatic_workspace_available = false;
    records.count = 0;
    effects.commit_result = .environment_failed;
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    _ = runtime.refreshAdmissionNoFail(binding, redaction);
    try std.testing.expect(runtime.store.find(id).?.enabled);
    try std.testing.expectEqual(null, effects.armed_at);
    try records.expect(0, .@"storage.health_changed", .@"error", .{ .store = "schedules", .from = "ready", .to = "write_failed", .origin = "environment" });
    try records.expect(1, .@"schedule.persistence_blocked", .@"error", .{ .health = "write_failed", .origin = "environment" });
    try std.testing.expectEqual(2, records.count);
}

test "source rebinding moves one source's identity and nothing else" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 5, .max_projection_bytes = 16 * 1024 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const Bound = struct { source: []const u8, generation: u64, moved: u64 };
    const bound = [_]Bound{
        .{ .source = "metask", .generation = 7, .moved = 9 },
        .{ .source = "metask", .generation = 7, .moved = 9 },
        .{ .source = "metask", .generation = 7, .moved = 9 },
        .{ .source = "metask", .generation = 6, .moved = 6 },
        .{ .source = "slot", .generation = 7, .moved = 7 },
    };
    var ids: [bound.len]u64 = undefined;
    for (bound, &ids) |value, *id| {
        var definition = testDefinition("plan", "inspect");
        definition.binding.model_ref.source_id = value.source;
        definition.binding.source_generation = value.generation;
        id.* = try runtime.create(definition, testBinding(), redaction);
    }
    // Paused and stopped definitions keep their identity like any other.
    try runtime.store.setEnabled(ids[1], 1, false, 100);
    runtime.store.markNeedsAttention(runtime.store.find(ids[2]).?, .permission_required, .user);
    const commits = effects.commits;
    for ([_]PersistenceHealth{ .read_failed, .corrupt, .write_failed, .outcome_unknown }) |health| {
        runtime.persistence_health = health;
        try std.testing.expect(!runtime.rebindSourceNoFail("metask", 7, 9, redaction));
    }
    try std.testing.expectEqual(commits, effects.commits);
    runtime.persistence_health = .ready;
    effects.commit_result = .failed;
    try std.testing.expect(!runtime.rebindSourceNoFail("metask", 7, 9, redaction));
    try std.testing.expectEqual(@as(u64, 7), runtime.store.find(ids[0]).?.binding.source_generation);
    runtime.persistence_health = .ready;
    effects.commit_result = .committed;
    // The second call finds nothing left to move and writes nothing.
    for (0..2) |_| try std.testing.expect(runtime.rebindSourceNoFail("metask", 7, 9, redaction));
    for ([_]PersistenceHealth{ .write_failed, .outcome_unknown, .read_failed, .corrupt }, [_]bool{ true, true, false, false }) |health, settled| {
        runtime.persistence_health = health;
        try std.testing.expectEqual(settled, runtime.rebindSourceNoFail("metask", 7, 9, redaction));
    }
    try std.testing.expectEqual(commits + 2, effects.commits);
    for (bound, ids, [_]Health{ .ready, .paused, .needs_attention, .ready, .ready }, 0..) |value, id, health, index| {
        const item = runtime.store.find(id).?;
        try std.testing.expectEqual(value.moved, item.binding.source_generation);
        try std.testing.expectEqual(@as(u64, if (index == 1) 2 else 1), item.epoch);
        try std.testing.expectEqual(health, item.health);
        try std.testing.expectEqual(health == .ready, item.enabled);
    }
}

test "credential release retains its protecting owner until a dirty Schedule commits" {
    const Scrub = struct {
        fn redact(_: *anyopaque, projection: MutableProjection, secret: []const u8) bool {
            if (secret.len == 0) return false;
            var changed = false;
            for ([_][]u8{ projection.title, projection.binding_model, projection.input }) |text| {
                while (std.mem.indexOf(u8, text, secret)) |offset| {
                    @memset(text[offset..][0..secret.len], '*');
                    changed = true;
                }
            }
            return changed;
        }
    };
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const id = try runtime.create(testDefinition("late-secret", "inspect"), testBinding(), testRedaction(&effects));
    const redaction: Redaction = .{ .context = &effects, .redact_fn = Scrub.redact, .contains_fn = noCredential };
    effects.commit_result = .failed;
    try std.testing.expect(!runtime.prepareCredentialRelease("late-secret", redaction));
    try std.testing.expectEqualStrings("late-secret", runtime.store.find(id).?.title);
    // A clean credential can leave even when unrelated persistence is down.
    try std.testing.expect(runtime.prepareCredentialRelease("other-secret", redaction));
    runtime.persistence_health = .ready;
    effects.commit_result = .committed;
    try std.testing.expect(runtime.prepareCredentialRelease("late-secret", redaction));
    try std.testing.expect(std.mem.indexOf(u8, runtime.store.find(id).?.title, "late-secret") == null);
}

test "clean credential admission ignores unrelated Schedule persistence failures" {
    for ([_]PersistenceHealth{ .unavailable, .read_failed, .corrupt, .write_failed, .outcome_unknown }) |health| {
        var effects: TestEffects = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        runtime.persistence_health = health;
        try std.testing.expect(!try runtime.prepareCredentialRedaction("new-secret", testRedaction(&effects)));
        try std.testing.expectEqual(@as(usize, 0), effects.commits);
        runtime.persistence_health = .ready;
        _ = try runtime.create(testDefinition("unrelated plan", "inspect"), testBinding(), testRedaction(&effects));
        runtime.persistence_health = health;
        const commits = effects.commits;
        try std.testing.expect(!try runtime.prepareCredentialRedaction("new-secret", testRedaction(&effects)));
        try std.testing.expectEqual(commits, effects.commits);
        try std.testing.expectEqual(health, runtime.persistence_health);
    }
}

test "matching credential admission preserves the dirty Schedule and rejects unhealthy persistence" {
    for ([_]PersistenceHealth{ .unavailable, .read_failed, .corrupt, .write_failed, .outcome_unknown }) |health| {
        var effects: TestEffects = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const id = try runtime.create(testDefinition("new-secret", "inspect"), testBinding(), testRedaction(&effects));
        const commits = effects.commits;
        runtime.persistence_health = health;
        const expected: Error = if (health == .outcome_unknown) error.ScheduledTaskPersistenceOutcomeUnknown else error.ScheduledTaskPersistenceUnavailable;
        try std.testing.expectError(expected, runtime.prepareCredentialRedaction("new-secret", testRedaction(&effects)));
        try std.testing.expectEqual(commits, effects.commits);
        try std.testing.expectEqualStrings("new-secret", runtime.store.find(id).?.title);
    }
}

test "a schedule file nobody can decode is set aside and its owner starts from nothing" {
    const limits: Limits = .{ .max_items = 1, .max_projection_bytes = 4096 };
    for ([_][]const u8{
        "not-json",
        "{\"schema_version\":3,\"next_id\":1,\"items\":[]}",
        "{\"schema_version\":1,\"next_id\":1,\"items\":[],\"extra\":true}",
        // A shape an old version wrote.
        "{\"schema_version\":1,\"next_id\":8,\"items\":[{\"id\":7,\"epoch\":3,\"title\":\"Legacy schedule\",\"execution_generation\":19,\"execution_protocol\":\"anthropic_messages\",\"execution_model\":\"legacy-model\",\"permission_profile\":\"approval_required\",\"input\":{\"kind\":\"text\",\"text\":\"inspect\"},\"recurrence\":{\"kind\":\"once\",\"at_unix_seconds\":200},\"enabled\":true,\"health\":\"ready\",\"failure_reason\":null,\"next_run_at_unix_seconds\":200,\"occurrences\":[]}]}",
    }) |bytes| {
        var effects: TestEffects = .{ .restored_bytes = bytes };
        var records: log.testing.Records = .{};
        var runtime = try Runtime.init(std.testing.allocator, limits, .{ .timer = effects.timer(), .log_sink = records.sink(), .persistence = effects.persistence() });
        defer runtime.deinit();
        try std.testing.expectEqual(PersistenceHealth.ready, runtime.persistenceHealth());
        try std.testing.expectEqual(1, effects.set_asides);
        try std.testing.expectEqual(0, effects.commits);
        try records.expect(0, .@"storage.opened", .info, .{ .store = "schedules" });
        try std.testing.expectEqual(1, records.count);
        _ = try runtime.create(testDefinition("new", "inspect"), testBinding(), testRedaction(&effects));

        // One that cannot be set aside is never written over.
        records = .{};
        effects = .{ .restored_bytes = bytes, .set_aside_error = error.AccessDenied };
        var blocked = try Runtime.init(std.testing.allocator, limits, .{ .timer = effects.timer(), .log_sink = records.sink(), .persistence = effects.persistence() });
        defer blocked.deinit();
        try std.testing.expectEqual(PersistenceHealth.corrupt, blocked.persistenceHealth());
        try records.expect(0, .@"storage.open_failed", .@"error", .{ .store = "schedules", .@"error" = "AccessDenied", .origin = "environment" });
        try records.expect(1, .@"schedule.persistence_blocked", .@"error", .{ .health = "corrupt", .origin = "environment" });
        try std.testing.expectEqual(2, records.count);
        try std.testing.expectError(error.ScheduledTaskPersistenceUnavailable, blocked.create(testDefinition("new", "inspect"), testBinding(), testRedaction(&effects)));
        try std.testing.expectEqual(0, effects.commits);
    }
}

test "a schedule file that could not be read is not offered to be replaced" {
    var effects: TestEffects = .{};
    var capability = effects.persistence();
    capability.restore_error = error.AccessDenied;
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 4096 }, .{ .timer = effects.timer(), .persistence = capability });
    defer runtime.deinit();
    try std.testing.expectEqual(PersistenceHealth.read_failed, runtime.persistenceHealth());
    try std.testing.expect(!runtime.persistenceRecoveryAvailable());
    try std.testing.expectEqual(PersistenceRecoveryOutcome.unavailable, runtime.recoverPersistence(testRedaction(&effects)));
    try std.testing.expectEqual(0, effects.commits + effects.set_asides);
}

test "running out of memory while reading schedules sets nothing aside" {
    var effects: TestEffects = .{ .restored_bytes = "{\"schema_version\":1,\"next_id\":1,\"items\":[]}" };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Runtime.init(failing.allocator(), .{ .max_items = 1, .max_projection_bytes = 4096 }, .{ .persistence = effects.persistence() }));
    try std.testing.expectEqual(0, effects.commits + effects.set_asides);
}

test "occurrence claim owns launch facts across later store replacement" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 2,
        .max_projection_bytes = 4096,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(
        testDefinition("first", "launch input"),
        testBinding(),
        redaction,
    );
    _ = runtime.takeChanged();
    var claim = try runtime.beginOccurrence(
        id,
        200,
        200,
        .manual,
        1,
        redaction,
    );
    defer claim.deinit();
    _ = try runtime.create(
        testDefinition("second", "other input"),
        testBinding(),
        redaction,
    );
    try std.testing.expectEqualStrings("first", claim.title);
    try std.testing.expectEqualStrings("launch input", claim.input);
}

test "consecutive skips retain the active Task and pending completion beyond history capacity" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .notifier = effects.notifier(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("long running", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    tasks.active_task_id = 42;
    for (1..state.max_occurrence_history * 2) |n| {
        effects.now = 200 + @as(u64, @intCast(n)) * 60;
        testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
        try std.testing.expectError(error.PreviousTaskActive, testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
    }
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(state.max_occurrence_history, item.occurrence_count);
    try std.testing.expectEqual(@as(u64, 42), item.last_occurrence.?.task_id);
    try std.testing.expectEqual(NotificationKind.skipped, effects.notification_kind.?);
    try std.testing.expectEqual(@as(u64, 42), effects.notification_task_id);
    try std.testing.expect(runtime.hasPendingSubmittedOccurrence(42));
    // A previously valid empty skipped Task id must not erase the retained blocker.
    item.occurrence_history[item.occurrence_count - 1].task_id = 0;
    item.last_occurrence.?.task_id = 0;
    try std.testing.expectError(error.PreviousTaskActive, testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
    tasks.active_task_id = 0;
    tasks.terminal = .{ .outcome = .completed };
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(42));
    try std.testing.expectEqual(@as(u64, 43), try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
}

test "full protected history stops without eviction or an overdue timer retry" {
    for ([_]PersistenceCommit{ .committed, .failed, .outcome_unknown }) |result| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
            .timer = effects.timer(),
            .persistence = effects.persistence(),
        });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("protected", "inspect"), testBinding(), redaction);
        _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
        const item = runtime.store.find(id).?;
        for (0..state.max_occurrence_history) |n|
            try runtime.store.claim(item, 101 + @as(u64, @intCast(n)), 101 + @as(u64, @intCast(n)), .manual);
        effects.commit_result = result;
        effects.now = 200;
        testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
        try std.testing.expectEqual(@as(u64, 42), tasks.next_task_id);
        const retained = runtime.store.find(id).?;
        try std.testing.expectEqual(state.max_occurrence_history, retained.occurrence_count);
        for (retained.occurrences()) |occurrence|
            try std.testing.expectEqual(state.OccurrenceResult.claimed, occurrence.result);
        switch (result) {
            .committed => {
                try std.testing.expectEqual(Health.needs_attention, retained.health);
                try std.testing.expectEqual(FailureReason.capacity_reached, retained.failure_reason.?);
            },
            .failed, .environment_failed => try std.testing.expectEqual(PersistenceHealth.write_failed, runtime.persistenceHealth()),
            .outcome_unknown => try std.testing.expectEqual(PersistenceHealth.outcome_unknown, runtime.persistenceHealth()),
        }
    }
}

test "preflight policy follows the preflight's closed categories" {
    for ([_]TaskPreflight{ .wait, .{ .retry = .unavailable }, .{ .retry = .execution_changed }, .out_of_memory }) |result| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{ .preflight_result = result };
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("preflight", "inspect"), testBinding(), redaction);
        _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
        effects.now = 200;
        const commits = effects.commits;
        testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
        try std.testing.expectEqual(commits, effects.commits);
        try std.testing.expectEqual(@as(usize, 0), runtime.store.find(id).?.occurrence_count);
        switch (result) {
            .wait => try std.testing.expect(runtime.hasTaskHistoryWaits()),
            .retry => try std.testing.expectEqual(@as(?u64, 260), effects.armed_at),
            .out_of_memory => {
                try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
                // Tried again in the next second, not on every wake.
                _ = runtime.rearmNoFail(testBinding(), redaction);
                try std.testing.expect(!runtime.alarmOverdue());
                effects.now = 201;
                try std.testing.expect(runtime.alarmOverdue());
            },
            .ready => unreachable,
        }
    }
}

test "transient preflight failure retries without a claim and runs only the latest due occurrence" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{ .preflight_error = .unavailable };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("preflight", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    const commits = effects.commits;
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 260), effects.armed_at);
    effects.now = 259;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 260), effects.armed_at);
    effects.now = 260;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 320), effects.armed_at);
    try std.testing.expectEqual(commits, effects.commits);
    try std.testing.expectEqual(@as(usize, 0), runtime.store.find(id).?.occurrence_count);
    try std.testing.expectEqual(Health.ready, runtime.store.find(id).?.health);
    try std.testing.expectError(error.ScheduledTaskPreflightUnavailable, testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
    try std.testing.expectEqual(commits, effects.commits);
    tasks.preflight_error = null;
    effects.now = 382;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(@as(usize, 1), item.occurrence_count);
    try std.testing.expectEqual(@as(u64, 380), item.occurrences()[0].planned_at_unix_seconds);
    try std.testing.expectEqual(@as(?u64, 440), effects.armed_at);
}

test "unavailable binding cancels an armed timer without invalidating a due definition" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("replacement", "inspect"), testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    const commits = effects.commits;
    var unavailable = testBinding();
    unavailable.available = false;
    _ = runtime.refreshAdmissionNoFail(unavailable, redaction);
    try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
    effects.now = 200;
    testOnTimer(&runtime, unavailable, redaction, tasks.effects());
    try std.testing.expectEqual(commits, effects.commits);
    try std.testing.expectEqual(Health.ready, runtime.store.find(id).?.health);
    try std.testing.expectEqual(@as(usize, 0), runtime.store.find(id).?.occurrence_count);
}

test "late timer claims only the latest due interval and advances past wake time" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("late", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 399;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(@as(usize, 1), item.occurrence_count);
    try std.testing.expectEqual(@as(u64, 380), item.last_occurrence.?.planned_at_unix_seconds);
    try std.testing.expectEqual(@as(u64, 399), item.last_occurrence.?.triggered_at_unix_seconds);
    try std.testing.expectEqual(@as(?u64, 440), effects.armed_at);
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
}

test "attention requires editing while enable acknowledgements describe reconciled state" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("attention", "inspect"), testBinding(), redaction);
    try std.testing.expect(!try runtime.setEnabled(id, 1, false, testBinding(), redaction));
    var changed = testBinding();
    changed.admit_fn = invalidTestBinding;
    try std.testing.expect(!try runtime.setEnabled(id, 2, true, changed, redaction));
    const epoch = try runtime.epoch(id);
    try std.testing.expectError(error.ScheduledTaskNeedsAttention, runtime.setEnabled(id, epoch, false, changed, redaction));
    try std.testing.expectError(error.ScheduledTaskNeedsAttention, runtime.setEnabled(id, epoch, true, changed, redaction));
    try std.testing.expectError(error.ScheduledTaskNeedsAttention, testRunNow(&runtime, id, epoch, testBinding(), redaction, tasks.effects()));
    try std.testing.expectEqual(@as(u64, 42), tasks.next_task_id);
    try runtime.update(id, epoch, testDefinition("confirmed", "inspect"), testBinding(), redaction);
    try std.testing.expectEqual(Health.ready, runtime.store.find(id).?.health);
}

test "environment refresh preserves each fixed binding without a global selection revision" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 4096 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("stable", "inspect"), testBinding(), redaction);
    try std.testing.expect(!runtime.refreshAdmissionNoFail(testBinding(), redaction));
    const item = testing.item(&runtime, id).?;
    try std.testing.expect(item.enabled);
    try std.testing.expectEqual(Health.ready, item.health);
    try std.testing.expectEqual(@as(u64, 1), item.binding.source_generation);
}

test "temporary execution unavailability does not durably invalidate schedules" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 1,
        .max_projection_bytes = 4096,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(
        testDefinition("cold start", "inspect"),
        testBinding(),
        redaction,
    );
    const commits_before = effects.commits;
    var unavailable = testBinding();
    unavailable.available = false;

    try std.testing.expect(!runtime.refreshAdmissionNoFail(unavailable, redaction));
    try std.testing.expectEqual(commits_before, effects.commits);
    const item = testing.item(&runtime, id).?;
    try std.testing.expect(item.enabled);
    try std.testing.expectEqual(Health.ready, item.health);
    try std.testing.expectEqual(@as(?FailureReason, null), item.failure_reason);
}

test "persistence health failure remains observable through change latch" {
    var effects: TestEffects = .{ .commit_result = .failed };
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 1,
        .max_projection_bytes = 4096,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    try std.testing.expectError(
        error.ScheduledTaskPersistenceFailed,
        runtime.create(
            testDefinition("first", "input"),
            testBinding(),
            testRedaction(&effects),
        ),
    );
    try std.testing.expectEqual(PersistenceHealth.write_failed, runtime.persistenceHealth());
    try std.testing.expect(runtime.takeChanged());
    try std.testing.expect(!runtime.takeChanged());
}

test "explicit Schedule recovery preserves memory and only reopens committed persistence" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 1,
        .max_projection_bytes = 4096,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const id = try runtime.create(
        testDefinition("retained", "current memory"),
        testBinding(),
        testRedaction(&effects),
    );
    testing.setPersistenceHealth(&runtime, .corrupt);
    try std.testing.expect(runtime.persistenceRecoveryAvailable());

    // A recovery the store refused is recorded once.
    var records: log.testing.Records = .{ .only = .@"storage.recovery_failed" };
    runtime.log_sink = records.sink();
    effects.set_aside_error = error.AccessDenied;
    try std.testing.expectEqual(
        PersistenceRecoveryOutcome.failed,
        runtime.recoverPersistence(testRedaction(&effects)),
    );
    runtime.log_sink = null;
    try std.testing.expectEqual(@as(usize, 1), records.count);
    try records.expect(0, .@"storage.recovery_failed", .@"error", .{ .store = "schedules", .stage = "set_aside", .@"error" = "AccessDenied", .origin = "environment" });
    try std.testing.expectEqual(PersistenceHealth.corrupt, runtime.persistenceHealth());
    try std.testing.expect(testing.item(&runtime, id) != null);

    effects.set_aside_error = null;
    effects.commit_result = .outcome_unknown;
    try std.testing.expectEqual(
        PersistenceRecoveryOutcome.outcome_unknown,
        runtime.recoverPersistence(testRedaction(&effects)),
    );
    try std.testing.expectEqual(PersistenceHealth.outcome_unknown, runtime.persistenceHealth());
    try std.testing.expect(testing.item(&runtime, id) != null);

    effects.commit_result = .committed;
    try std.testing.expectEqual(
        PersistenceRecoveryOutcome.recovered,
        runtime.recoverPersistence(testRedaction(&effects)),
    );
    try std.testing.expectEqual(PersistenceHealth.ready, runtime.persistenceHealth());
    try std.testing.expect(testing.item(&runtime, id) != null);
    // Only the damaged file was set aside; what was saved before an unknown
    // outcome is what memory holds.
    try std.testing.expectEqual(@as(usize, 2), effects.set_asides);
}

test "submitted Task identity remains in memory when Schedule commit fails" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 1,
        .max_projection_bytes = 4096,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(
        testDefinition("retained Task", "inspect"),
        testBinding(),
        redaction,
    );
    effects.fail_commit_at = 3;

    try std.testing.expectEqual(
        @as(u64, 42),
        try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()),
    );
    try std.testing.expectEqual(PersistenceHealth.write_failed, runtime.persistenceHealth());
    const occurrence = testing.item(&runtime, id).?.last_occurrence.?;
    try std.testing.expectEqual(state.OccurrenceResult.submitted, occurrence.result);
    try std.testing.expectEqual(@as(u64, 42), occurrence.task_id);
    try std.testing.expectEqual(@as(?OccurrenceTaskOutcome, null), occurrence.task_outcome);

    try std.testing.expectEqual(
        PersistenceRecoveryOutcome.recovered,
        runtime.recoverPersistence(redaction),
    );
    try std.testing.expectEqual(PersistenceHealth.ready, runtime.persistenceHealth());
    try std.testing.expectEqual(
        @as(u64, 42),
        testing.item(&runtime, id).?.last_occurrence.?.task_id,
    );
}

test "unavailable Task does not block later Schedule completion reconciliation" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{ .next_task_id = 41 };
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 2,
        .max_projection_bytes = 4096,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .notifier = effects.notifier(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const first = try runtime.create(
        testDefinition("missing", "inspect first"),
        testBinding(),
        redaction,
    );
    const second = try runtime.create(
        testDefinition("complete", "inspect second"),
        testBinding(),
        redaction,
    );
    try std.testing.expectEqual(
        @as(u64, 41),
        try testRunNow(&runtime, first, 1, testBinding(), redaction, tasks.effects()),
    );
    try std.testing.expectEqual(
        @as(u64, 42),
        try testRunNow(&runtime, second, 1, testBinding(), redaction, tasks.effects()),
    );
    tasks.unavailable_task_id = 41;
    tasks.terminal_task_id = 42;
    tasks.terminal = .{
        .outcome = .completed,
    };

    try std.testing.expect(runtime.reconcileNoFail(
        testBinding(),
        redaction,
        tasks.effects(),
    ));
    const missing = testing.item(&runtime, first).?.last_occurrence.?;
    try std.testing.expectEqual(
        OccurrenceTaskOutcome.unavailable,
        missing.task_outcome.?,
    );
    try std.testing.expect(missing.notification_sent);
    const completed = testing.item(&runtime, second).?.last_occurrence.?;
    try std.testing.expectEqual(
        OccurrenceTaskOutcome.completed,
        completed.task_outcome.?,
    );
    try std.testing.expect(completed.notification_sent);
    try std.testing.expectEqual(@as(usize, 1), effects.notifications);
    try std.testing.expectEqual(@as(u64, 42), effects.notification_task_id);
}

/// The `taskCause` the projection gives the definition's latest occurrence.
fn expectProjectedTaskCause(runtime: *const Runtime, tasks: *TestTasks, expected: ?[]const u8) !void {
    const Text = struct {
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) ViewError!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
    };
    var context: u8 = 0;
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try runtime.writeProjection(&writer, .{ .context = &context, .write_json_fn = Text.write }, testBinding(), tasks.effects());
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    const occurrences = parsed.value.array.items[0].object.get("occurrences").?.array.items;
    const occurrence = occurrences[occurrences.len - 1].object;
    // The outcome the occurrence recorded stays, whatever the Task says now.
    try std.testing.expectEqualStrings("failed", occurrence.get("taskOutcome").?.string);
    if (expected) |cause|
        try std.testing.expectEqualStrings(cause, occurrence.get("taskCause").?.string)
    else
        try std.testing.expect(occurrence.get("taskCause").? == .null);
}

test "an occurrence's Task cause is read from its Task when projected, and none once the Task is gone" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{
        .max_items = 1,
        .max_projection_bytes = 8192,
    }, .{
        .timer = effects.timer(),
        .persistence = effects.persistence(),
        .notifier = effects.notifier(),
    });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("breaker", "inspect"), testBinding(), redaction);
    try std.testing.expectEqual(@as(u64, 42), try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
    tasks.terminal = .{ .outcome = .failed, .cause = .environment_unavailable };
    try std.testing.expect(runtime.reconcileNoFail(testBinding(), redaction, tasks.effects()));
    try std.testing.expectEqual(OccurrenceTaskOutcome.failed, testing.item(&runtime, id).?.last_occurrence.?.task_outcome.?);
    try expectProjectedTaskCause(&runtime, &tasks, "environment_unavailable");
    // The Task's first Run no longer ended the way the occurrence recorded.
    tasks.terminal = .{ .outcome = .completed };
    try expectProjectedTaskCause(&runtime, &tasks, null);
    // The Task is gone.
    tasks.terminal = .{ .outcome = .failed, .cause = .environment_unavailable };
    tasks.unavailable_task_id = 42;
    try expectProjectedTaskCause(&runtime, &tasks, null);
}

test "a run with a step nobody approved completes, says so, and leaves its plan running" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("unattended", "inspect");
    definition.permission_profile = .auto_review;
    const id = try runtime.create(definition, testBinding(), redaction);
    try std.testing.expectEqual(@as(u64, 42), try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
    try std.testing.expectEqual(PermissionProfile.auto_review, tasks.launched_profile.?);
    tasks.terminal = .{ .outcome = .completed, .unapproved_steps = true };
    try std.testing.expect(runtime.reconcileNoFail(testBinding(), redaction, tasks.effects()));
    const item = testing.item(&runtime, id).?;
    try std.testing.expectEqual(Health.ready, item.health);
    try std.testing.expect(item.enabled);
    try std.testing.expectEqual(OccurrenceTaskOutcome.completed, item.last_occurrence.?.task_outcome.?);
    try std.testing.expect(item.last_occurrence.?.reason == null);
    try std.testing.expectEqual(NotificationKind.completed_unapproved, effects.notification_kind.?);
    try std.testing.expectEqual(@as(u64, 42), effects.notification_task_id);
}

test "a failed run with a step nobody approved is announced as failed" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("unattended", "inspect"), testBinding(), redaction);
    _ = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    tasks.terminal = .{ .outcome = .failed, .unapproved_steps = true };
    try std.testing.expect(runtime.reconcileNoFail(testBinding(), redaction, tasks.effects()));
    try std.testing.expectEqual(NotificationKind.failed, effects.notification_kind.?);
    try std.testing.expectEqual(Health.ready, testing.item(&runtime, id).?.health);
}

test "an older run stopped for permission still reads back and keeps its plan needing attention" {
    var bytes: [8192]u8 = undefined;
    var effects: TestEffects = .{ .durable_storage = &bytes };
    var tasks: TestTasks = .{};
    const limits: Limits = .{ .max_items = 1, .max_projection_bytes = 8192 };
    var runtime = try Runtime.init(std.testing.allocator, limits, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("scheduled", "inspect"), testBinding(), redaction);
    _ = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    tasks.terminal = .{ .outcome = .stopped };
    try std.testing.expect(runtime.reconcileNoFail(testBinding(), redaction, tasks.effects()));
    // What a run that stopped for permission left before this version.
    var candidate = try runtime.store.clone(std.testing.allocator);
    var owned = true;
    defer if (owned) candidate.deinit();
    const old = candidate.find(id).?;
    old.occurrence_history[0].reason = .permission_required;
    old.last_occurrence.?.reason = .permission_required;
    candidate.markNeedsAttention(old, .permission_required, .user);
    try runtime.commitCandidate(&candidate, redaction);
    runtime.replace(&candidate);
    owned = false;
    effects.restored_bytes = bytes[0..effects.durable_len];
    var restored = try Runtime.init(std.testing.allocator, limits, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer restored.deinit();
    const item = restored.store.find(id).?;
    try std.testing.expectEqual(Health.needs_attention, item.health);
    try std.testing.expectEqual(FailureReason.permission_required, item.failure_reason.?);
    try std.testing.expectEqual(FailureReason.permission_required, item.occurrences()[0].reason.?);
}

test "a due point whose previous run waits on an approval waits for that run instead of being skipped" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("hourly", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 3600 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    tasks.active_task_id = 42;
    tasks.awaiting_task_id = 42;
    // Due again while the first run's step waits on a person: that wait is
    // registered as over, nothing is skipped, and a retry is armed.
    effects.now = 3800;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqualSlices(u64, &.{42}, tasks.successorDueIds());
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
    try std.testing.expectEqual(@as(usize, 0), effects.notifications);
    try std.testing.expectEqual(@as(?u64, 3860), effects.armed_at);
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    // The step was denied and the run goes on, no longer waiting: the
    // retry still waits for it rather than skipping, and registers again.
    tasks.awaiting_task_id = 0;
    tasks.unattended_task_id = 42;
    effects.now = 3860;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqualSlices(u64, &.{ 42, 42 }, tasks.successorDueIds());
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
    try std.testing.expectEqual(@as(usize, 0), effects.notifications);
    // Once it ends, the point runs, late, at the time it was planned for.
    tasks.active_task_id = 0;
    tasks.unattended_task_id = 0;
    effects.now = 3920;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 44), tasks.next_task_id);
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(@as(u64, 3800), item.last_occurrence.?.planned_at_unix_seconds);
    try std.testing.expectEqual(@as(u64, 3920), item.last_occurrence.?.triggered_at_unix_seconds);
    try std.testing.expectEqual(@as(u64, 0), item.successor_of_task_id);
}

test "a due point skips as before when the previous run is busy, not waiting on an approval" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("hourly", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 3600 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    // Still running, or running a Run the user started (an attended Run
    // never answers that it awaits an approval nobody may give).
    tasks.active_task_id = 42;
    effects.now = 3800;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(usize, 0), tasks.successor_due_len);
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(state.OccurrenceResult.skipped, item.last_occurrence.?.result);
    try std.testing.expectEqual(FailureReason.previous_task_running, item.last_occurrence.?.reason.?);
    try std.testing.expectEqual(NotificationKind.skipped, effects.notification_kind.?);
    // A manual run while the first is busy is refused as before, even when
    // that run waits on an approval: the user is right there to answer it.
    tasks.awaiting_task_id = 42;
    try std.testing.expectError(error.PreviousTaskActive, testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
    try std.testing.expectEqual(@as(usize, 0), tasks.successor_due_len);
}

test "a due point that waited for an occurrence's run is skipped once a run the user started blocks instead" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("hourly", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 3600 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    tasks.active_task_id = 42;
    tasks.awaiting_task_id = 42;
    effects.now = 3800;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 42), runtime.store.find(id).?.successor_of_task_id);
    // The occurrence's run ended; the user goes on in the same Task and
    // leaves that run's card unanswered. Nothing bounds an attended wait, so
    // the point no longer waits for it: it is skipped, and says so.
    tasks.awaiting_task_id = 0;
    effects.now = 3860;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqualSlices(u64, &.{42}, tasks.successorDueIds());
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(@as(u64, 0), item.successor_of_task_id);
    try std.testing.expectEqual(state.OccurrenceResult.skipped, item.last_occurrence.?.result);
    try std.testing.expectEqual(FailureReason.previous_task_running, item.last_occurrence.?.reason.?);
    try std.testing.expectEqual(NotificationKind.skipped, effects.notification_kind.?);
}

test "pausing a plan forgets which run its due point was waiting for" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("hourly", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 3600 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    tasks.active_task_id = 42;
    tasks.awaiting_task_id = 42;
    effects.now = 3800;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 42), runtime.store.find(id).?.successor_of_task_id);
    _ = try runtime.setEnabled(id, 1, false, testBinding(), redaction);
    try std.testing.expectEqual(@as(u64, 0), runtime.store.find(id).?.successor_of_task_id);
}

test "a running occurrence projects whether its run waits on a person" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("waiting", "inspect"), testBinding(), redaction);
    _ = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    tasks.waiting_on_user_task_id = 42;
    const Text = struct {
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) ViewError!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
    };
    var context: u8 = 0;
    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try runtime.writeProjection(&writer, .{ .context = &context, .write_json_fn = Text.write }, testBinding(), tasks.effects());
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "\"taskOutcome\":null,\"taskCause\":null,\"unapprovedSteps\":false,\"awaitingApproval\":true") != null);
}

test "input continuation gate includes submitted occurrences skipped after earlier write failure" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{ .next_task_id = 41 };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 2, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const first = try runtime.create(testDefinition("first", "first"), testBinding(), redaction);
    const second = try runtime.create(testDefinition("second", "second"), testBinding(), redaction);
    _ = try testRunNow(&runtime, first, 1, testBinding(), redaction, tasks.effects());
    _ = try testRunNow(&runtime, second, 1, testBinding(), redaction, tasks.effects());
    tasks.terminal = .{ .outcome = .completed };
    effects.fail_commit_at = effects.commits + 1;
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 41), runtime.completion_confirmation_failed_task);
    try std.testing.expect(runtime.hasPendingSubmittedOccurrence(41));
    try std.testing.expect(runtime.hasPendingSubmittedOccurrence(42));
    try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(43));
    effects.fail_commit_at = null;
    try std.testing.expectEqual(PersistenceRecoveryOutcome.recovered, runtime.recoverPersistence(redaction));
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    try std.testing.expect(runtime.completion_confirmation_failed_task == null);
    try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(41));
    try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(42));
}

test "input continuation observes completion allocation failure even when persistence stays ready" {
    var observed_allocation_failure = false;
    for (0..12) |failure_index| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 4096 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("source", "source"), testBinding(), redaction);
        _ = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
        tasks.terminal = .{ .outcome = .completed };
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure_index });
        runtime.allocator = failing.allocator();
        defer runtime.allocator = std.testing.allocator;
        _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
        if (runtime.hasPendingSubmittedOccurrence(42)) {
            observed_allocation_failure = true;
            try std.testing.expectEqual(@as(?u64, 42), runtime.completion_confirmation_failed_task);
            // Clone/encode failure does not have to touch store health.
            try std.testing.expectEqual(.ready, runtime.persistenceHealth());
            runtime.allocator = std.testing.allocator;
            _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
            try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(42));
            try std.testing.expect(runtime.completion_confirmation_failed_task == null);
        }
    }
    try std.testing.expect(observed_allocation_failure);
}

test "an invalid plan cannot block a valid plan timer" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 2, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var invalid = testDefinition("invalid", "inspect");
    invalid.binding.source_generation = 2;
    const invalid_id = try runtime.create(invalid, testBinding(), redaction);
    const valid_id = try runtime.create(testDefinition("valid", "inspect"), testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    // Observing the change stops nothing; the due time does.
    try std.testing.expect(!runtime.refreshAdmissionNoFail(testBinding(), redaction));
    try std.testing.expectEqual(Health.ready, runtime.store.find(invalid_id).?.health);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(Health.needs_attention, runtime.store.find(invalid_id).?.health);
    try std.testing.expectEqual(@as(?u64, 200), effects.armed_at);
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(usize, 0), runtime.store.find(invalid_id).?.occurrence_count);
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(valid_id).?.occurrence_count);
    try std.testing.expectEqual(@as(u64, 42), runtime.store.find(valid_id).?.last_occurrence.?.task_id);
}

test "waiting and held schedules preserve their cursor and later run only their latest point" {
    for ([_]Admission{ .wait, .{ .hold = .signed_out }, .{ .hold = .other_account } }) |blocked| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        var admission: TestAdmission = .{ .value = blocked };
        var definition = testDefinition("blocked", "inspect");
        definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
        const id = try runtime.create(definition, admission.binding(), redaction);
        _ = runtime.setBackgroundAvailable(true, admission.binding(), redaction);
        const waits = blocked == .wait;
        // A wait is armed and retried; a hold is never armed.
        try std.testing.expectEqual(@as(?u64, if (waits) 200 else null), effects.armed_at);
        const commits = effects.commits;
        effects.now = 200;
        testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(?u64, if (waits) 260 else null), effects.armed_at);
        try std.testing.expectError(error.ScheduledTaskBindingWaiting, testRunNow(&runtime, id, 1, admission.binding(), redaction, tasks.effects()));
        try std.testing.expectEqual(commits, effects.commits);
        try std.testing.expectEqual(@as(usize, 0), effects.notifications);
        try std.testing.expectEqual(@as(usize, 0), runtime.store.find(id).?.occurrence_count);
        try std.testing.expectEqual(Health.ready, runtime.store.find(id).?.health);
        // Admitted again after several due points: one run, of the latest.
        admission.value = .{ .run = 1 };
        effects.now = 399;
        _ = runtime.refreshAdmissionNoFail(admission.binding(), redaction);
        testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
        try std.testing.expectEqual(@as(u64, 380), runtime.store.find(id).?.last_occurrence.?.planned_at_unix_seconds);
        try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    }
}

test "a recurring schedule skips a gone model, stays enabled and says so once" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var admission: TestAdmission = .{ .value = .skip };
    var definition = testDefinition("gone", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, admission.binding(), redaction);
    _ = runtime.setBackgroundAvailable(true, admission.binding(), redaction);
    // A manual run neither records nor moves the plan.
    try std.testing.expectError(error.ScheduledTaskBindingGone, testRunNow(&runtime, id, 1, admission.binding(), redaction, tasks.effects()));
    try std.testing.expectEqual(@as(usize, 0), runtime.store.find(id).?.occurrence_count);
    for ([_]u64{ 200, 260 }) |now| {
        effects.now = now;
        testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
        const item = runtime.store.find(id).?;
        try std.testing.expect(item.enabled and item.health == .ready);
        try std.testing.expectEqual(Occurrence{ .planned_at_unix_seconds = now, .triggered_at_unix_seconds = now, .source = .timer, .result = .skipped, .reason = .execution_changed }, item.last_occurrence.?);
        // The skip keeps the timer going rather than stopping it.
        try std.testing.expectEqual(@as(?u64, now + 60), effects.armed_at);
        try std.testing.expectEqual(@as(usize, 1), effects.notifications);
        try std.testing.expectEqual(NotificationKind.model_unavailable, effects.notification_kind.?);
    }
    admission.value = .{ .run = 1 };
    effects.now = 320;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    admission.value = .skip;
    effects.now = 380;
    testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(usize, 2), effects.notifications);
    try std.testing.expectEqual(NotificationKind.model_unavailable, effects.notification_kind.?);
}

test "a schedule that cannot run as bound stops without spending its run" {
    for ([_]Admission{ .skip, .stop }) |gone| for ([_]OccurrenceSource{ .timer, .manual }) |source| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        var admission: TestAdmission = .{};
        // Skipping the last point of a one-time plan would end it; a source
        // that is gone stops any plan.
        var definition = testDefinition("cannot run", "inspect");
        if (gone == .stop) definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
        const id = try runtime.create(definition, admission.binding(), redaction);
        _ = runtime.setBackgroundAvailable(true, admission.binding(), redaction);
        admission.value = gone;
        switch (source) {
            .timer => {
                effects.now = 200;
                testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
            },
            .manual => try std.testing.expectError(error.ScheduledTaskBindingGone, testRunNow(&runtime, id, 1, admission.binding(), redaction, tasks.effects())),
        }
        const item = runtime.store.find(id).?;
        try std.testing.expect(!item.enabled);
        try std.testing.expectEqual(Health.needs_attention, item.health);
        try std.testing.expectEqual(FailureReason.execution_changed, item.failure_reason.?);
        try std.testing.expectEqual(@as(usize, 0), item.occurrence_count);
        try std.testing.expectEqual(@as(?u64, null), item.last_timer_planned_at_unix_seconds);
        try std.testing.expectEqual(NotificationKind.needs_attention, effects.notification_kind.?);
        try std.testing.expectEqual(@as(u64, 42), tasks.next_task_id);
        if (gone == .stop) continue;
        // Edited onto a model that runs, at a new time, it runs then.
        admission.value = .{ .run = 1 };
        var edited = testDefinition("cannot run", "inspect");
        edited.recurrence = .{ .once = .{ .at_unix_seconds = 300 } };
        try runtime.update(id, item.epoch, edited, admission.binding(), redaction);
        effects.now = 300;
        testOnTimer(&runtime, admission.binding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(u64, 300), runtime.store.find(id).?.last_occurrence.?.planned_at_unix_seconds);
        try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    };
}

test "a one-time plan waits for a run still going instead of skipping its only run" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("once", "inspect"), testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    tasks.active_task_id = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expect(runtime.store.find(id).?.health == .ready and runtime.store.find(id).?.occurrence_count == 1);
    try std.testing.expectEqual(@as(?u64, 260), effects.armed_at);
    try std.testing.expectEqual(@as(usize, 0), effects.notifications);
    tasks.active_task_id = 0;
    effects.now = 260;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 200), runtime.store.find(id).?.last_occurrence.?.planned_at_unix_seconds);
    try std.testing.expectEqual(@as(u64, 44), tasks.next_task_id);
}

test "running a paused plan by hand reports a binding that cannot run and changes nothing" {
    for ([_]Admission{ .skip, .stop }) |gone| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        var admission: TestAdmission = .{};
        const id = try runtime.create(testDefinition("paused", "inspect"), admission.binding(), redaction);
        try std.testing.expect(!try runtime.setEnabled(id, 1, false, admission.binding(), redaction));
        admission.value = gone;
        effects.now = 300;
        const commits = effects.commits;
        try std.testing.expectError(error.ScheduledTaskBindingGone, testRunNow(&runtime, id, 2, admission.binding(), redaction, tasks.effects()));
        try std.testing.expectEqual(Health.paused, runtime.store.find(id).?.health);
        try std.testing.expectEqual(commits, effects.commits);
        try std.testing.expectEqual(@as(usize, 0), effects.notifications);
    }
}

test "only a command's own definitions stop, and only when their source is gone" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 3, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var admission: TestAdmission = .{};
    var ids: [3]u64 = undefined;
    for ([_][]const u8{ "slot-a", "slot-b", "slot-a" }, &ids) |source, *id| {
        var definition = testDefinition("plan", "inspect");
        definition.binding.model_ref.source_id = source;
        id.* = try runtime.create(definition, admission.binding(), redaction);
    }
    try std.testing.expect(!try runtime.setEnabled(ids[2], 1, false, admission.binding(), redaction));
    admission.gone_source = "slot-a";
    // Seeing the change, or editing another definition, judges none of them.
    try std.testing.expect(!runtime.refreshAdmissionNoFail(admission.binding(), redaction));
    var edited = testDefinition("edited", "inspect");
    edited.binding.model_ref.source_id = "slot-b";
    try runtime.update(ids[1], 1, edited, admission.binding(), redaction);
    try std.testing.expect(!runtime.stopGoneSourceNoFail("slot-b", admission.binding(), redaction));
    try std.testing.expectEqual(Health.ready, runtime.store.find(ids[0]).?.health);
    // The command on their own source stops what is enabled there, quietly:
    // the user is looking at the change they just made.
    try std.testing.expect(runtime.stopGoneSourceNoFail("slot-a", admission.binding(), redaction));
    try std.testing.expectEqual(Health.needs_attention, runtime.store.find(ids[0]).?.health);
    try std.testing.expectEqual(Health.ready, runtime.store.find(ids[1]).?.health);
    try std.testing.expectEqual(Health.paused, runtime.store.find(ids[2]).?.health);
    try std.testing.expectEqual(@as(usize, 0), effects.notifications);
    // Resuming the paused one judges it alone.
    try std.testing.expect(!try runtime.setEnabled(ids[2], 2, true, admission.binding(), redaction));
    try std.testing.expectEqual(Health.needs_attention, runtime.store.find(ids[2]).?.health);
}

test "preflight failure isolates one plan across lifecycle wakes and store replacements" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{ .preflight_blocked_title = "blocked" };
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 3, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const blocked = try runtime.create(testDefinition("blocked", "inspect"), testBinding(), redaction);
    const valid = try runtime.create(testDefinition("valid", "inspect"), testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 200), effects.armed_at);
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(valid).?.occurrence_count);
    try std.testing.expectEqual(@as(usize, 0), runtime.store.find(blocked).?.occurrence_count);
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(?u64, 260), effects.armed_at);
    tasks.preflight_blocked_title = null;
    effects.now = 260;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 44), tasks.next_task_id);
}

test "allocation failure before launch never strands a committed claim" {
    var failures: usize = 0;
    for (0..40) |index| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("allocation", "inspect"), testBinding(), redaction);
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        runtime.allocator = failing.allocator();
        const result = testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
        runtime.allocator = std.testing.allocator;
        if (result) |_| {} else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
        }
        for (runtime.store.find(id).?.occurrences()) |occurrence|
            try std.testing.expect(occurrence.result != .claimed);
        if (tasks.next_task_id == 42) {
            try std.testing.expectEqual(@as(usize, 0), runtime.store.find(id).?.occurrence_count);
            try std.testing.expectEqual(PersistenceHealth.ready, runtime.persistenceHealth());
            _ = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
        } else {
            try std.testing.expectEqual(@as(u64, 42), runtime.store.find(id).?.occurrences()[0].task_id);
        }
    }
    try std.testing.expect(failures > 0);
}

test "only a confirmed launch rejection rearms the timer for another due schedule" {
    for ([_]PersistenceCommit{ .committed, .failed, .outcome_unknown }) |commit| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{ .rejection = .{ .cause = error.TaskCapacity, .reason = .capacity_reached, .task_id = 0 }, .launch_effects = &effects, .launch_commit = commit };
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 2, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const first = try runtime.create(testDefinition("first", "inspect"), testBinding(), redaction);
        const second = try runtime.create(testDefinition("second", "inspect"), testBinding(), redaction);
        _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
        effects.now = 200;
        testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(usize, 0), runtime.store.find(second).?.occurrence_count);
        if (commit == .committed) {
            try std.testing.expectEqual(Health.needs_attention, runtime.store.find(first).?.health);
            try std.testing.expectEqual(@as(?u64, 200), effects.armed_at);
            tasks.rejection = null;
            testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
            try std.testing.expectEqual(@as(u64, 42), runtime.store.find(second).?.last_occurrence.?.task_id);
        } else {
            try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
            try std.testing.expect(runtime.persistenceHealth() != .ready);
        }
    }
}

test "rejected launch notification follows a confirmed Schedule commit" {
    for ([_]PersistenceCommit{ .committed, .failed, .outcome_unknown }) |commit| {
        var effects: TestEffects = .{};
        var tasks: TestTasks = .{ .rejection = .{ .cause = error.QueueFull, .reason = .capacity_reached, .task_id = 42 }, .launch_effects = &effects, .launch_commit = commit };
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence(), .notifier = effects.notifier() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("rejected", "inspect"), testBinding(), redaction);
        try std.testing.expectError(error.QueueFull, testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects()));
        try std.testing.expectEqual(@as(usize, if (commit == .committed) 1 else 0), effects.notifications);
        if (commit == .committed) try std.testing.expectEqual(@as(u64, 42), effects.notification_task_id);
        try std.testing.expectEqual(@as(u64, 42), runtime.store.find(id).?.occurrences()[0].task_id);
    }
}

test "same-second manual occurrences reconcile by their actual Task identity" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const id = try runtime.create(testDefinition("manual", "inspect"), testBinding(), redaction);
    const first = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    const second = try testRunNow(&runtime, id, 1, testBinding(), redaction, tasks.effects());
    tasks.terminal = .{ .outcome = .completed };
    tasks.terminal_task_id = first;
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(first));
    try std.testing.expect(runtime.hasPendingSubmittedOccurrence(second));
    try std.testing.expectEqual(@as(?TaskOutcome, null), runtime.store.find(id).?.occurrences()[1].task_outcome);
    tasks.terminal_task_id = second;
    tasks.terminal = .{ .outcome = .failed };
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    try std.testing.expect(!runtime.hasPendingSubmittedOccurrence(second));
    try std.testing.expectEqual(TaskOutcome.completed, runtime.store.find(id).?.occurrences()[0].task_outcome.?);
    try std.testing.expectEqual(TaskOutcome.failed, runtime.store.find(id).?.last_occurrence.?.task_outcome.?);
}

test "startup claim recovery is fail closed on allocation failure and explicit recovery settles every claim" {
    for (0..8) |index| {
        var effects: TestEffects = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("interrupted", "inspect"), testBinding(), redaction);
        const item = runtime.store.find(id).?;
        try runtime.store.claim(item, 100, 100, .manual);
        try runtime.store.claim(item, 101, 101, .manual);
        // A later record must not hide an older interrupted claim.
        try runtime.store.markSkipped(item, 200, 200, 0);
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = index });
        runtime.allocator = failing.allocator();
        const recovered = runtime.settleInterruptedNoFail(redaction);
        runtime.allocator = std.testing.allocator;
        if (!recovered) {
            try std.testing.expectEqual(PersistenceHealth.write_failed, runtime.persistenceHealth());
            _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
            try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
            try std.testing.expectEqual(PersistenceRecoveryOutcome.recovered, runtime.recoverPersistence(redaction));
        }
        const restored = runtime.store.find(id).?;
        try std.testing.expectEqual(Health.needs_attention, restored.health);
        for (restored.occurrences()[0..2]) |occurrence| {
            try std.testing.expectEqual(state.OccurrenceResult.rejected, occurrence.result);
            try std.testing.expectEqual(FailureReason.host_interrupted, occurrence.reason.?);
        }
        try std.testing.expectEqual(state.OccurrenceResult.skipped, restored.last_occurrence.?.result);
    }
}

test "backward wall-clock movement cannot replay a consumed timer occurrence" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("clock", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    effects.now = 100;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
    try std.testing.expectEqual(@as(?u64, 260), effects.armed_at);
}

test "failed Schedule mutations cancel an existing timer without publishing their candidate" {
    for ([_]PersistenceCommit{ .failed, .outcome_unknown }) |commit| {
        var effects: TestEffects = .{};
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer runtime.deinit();
        const redaction = testRedaction(&effects);
        const id = try runtime.create(testDefinition("retained", "inspect"), testBinding(), redaction);
        _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
        _ = runtime.takeChanged();
        effects.commit_result = commit;
        const result = runtime.setEnabled(id, 1, false, testBinding(), redaction);
        if (commit == .failed) {
            try std.testing.expectError(error.ScheduledTaskPersistenceFailed, result);
        } else try std.testing.expectError(error.ScheduledTaskPersistenceOutcomeUnknown, result);
        try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
        try std.testing.expect(runtime.takeChanged());
        try std.testing.expectEqual(Health.ready, runtime.store.find(id).?.health);
        try std.testing.expectEqual(@as(u64, 1), runtime.store.find(id).?.epoch);
    }
}

test "restart never replays a launched occurrence after a failed or indeterminate result commit" {
    const storage = try std.testing.allocator.alloc(u8, persistence.max_store_bytes);
    defer std.testing.allocator.free(storage);
    const Scenario = struct { commit: PersistenceCommit, landed: bool };
    for ([_]Scenario{ .{ .commit = .failed, .landed = false }, .{ .commit = .outcome_unknown, .landed = false }, .{ .commit = .outcome_unknown, .landed = true } }) |scenario| {
        var effects: TestEffects = .{ .durable_storage = storage, .unknown_landed = scenario.landed };
        var tasks: TestTasks = .{ .launch_effects = &effects, .launch_commit = scenario.commit };
        var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        const redaction = testRedaction(&effects);
        const id = runtime.create(testDefinition("restart", "inspect"), testBinding(), redaction) catch |err| {
            runtime.deinit();
            return err;
        };
        _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
        effects.now = 200;
        testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(u64, 42), runtime.store.find(id).?.occurrences()[0].task_id);
        try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
        runtime.deinit();
        effects.restored_bytes = storage[0..effects.durable_len];
        effects.commit_result = .committed;
        var restored = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
        defer restored.deinit();
        _ = restored.settleInterruptedNoFail(redaction);
        _ = restored.setBackgroundAvailable(true, testBinding(), redaction);
        effects.now = 400;
        testOnTimer(&restored, testBinding(), redaction, tasks.effects());
        try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
        const occurrence = restored.store.find(id).?.occurrences()[0];
        if (scenario.landed) {
            try std.testing.expectEqual(state.OccurrenceResult.submitted, occurrence.result);
            try std.testing.expectEqual(@as(u64, 42), occurrence.task_id);
        } else {
            try std.testing.expectEqual(state.OccurrenceResult.rejected, occurrence.result);
            try std.testing.expectEqual(FailureReason.host_interrupted, occurrence.reason.?);
        }
    }
}

test "unrelated mutations retain in-process redaction facts" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 2, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    const first = try runtime.create(testDefinition("[redacted]", "[redacted]"), testBinding(), redaction);
    runtime.store.find(first).?.title_redacted = true;
    runtime.store.find(first).?.input.redacted = true;
    _ = try runtime.create(testDefinition("unrelated", "inspect"), testBinding(), redaction);
    try std.testing.expect(runtime.store.find(first).?.title_redacted);
    try std.testing.expect(runtime.store.find(first).?.input.redacted);
}

test "late calendar wake selects one latest local occurrence and advances past the DST fold" {
    var records: log.testing.Records = .{ .only = .@"schedule.occurrence" };
    var effects: TestEffects = .{ .now = 1_793_424_600 };
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .log_sink = records.sink(), .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("calendar", "inspect");
    definition.recurrence = .{ .calendar = .{ .start_at_unix_seconds = effects.now, .timezone = .@"America/New_York", .frequency = .daily } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 1_793_513_400; // Second 01:10, after the first 01:30 has passed.
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try records.expect(0, .@"schedule.occurrence", .info, .{ .schedule_id = id, .source = "timer", .result = "submitted", .late_s = 2400, .missed_points = 1, .task_id = 42 });
    try std.testing.expectEqual(1, records.count);
    const occurrence = runtime.store.find(id).?.occurrences()[0];
    try std.testing.expectEqual(@as(u64, 1_793_511_000), occurrence.planned_at_unix_seconds);
    try std.testing.expectEqual(@as(?u64, 1_793_601_000), effects.armed_at);
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
}

test "creation timezone is captured once and survives edits and restart" {
    var effects: TestEffects = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("zone", "inspect");
    definition.recurrence = .{ .calendar = .{ .start_at_unix_seconds = 200, .timezone = .@"Asia/Shanghai", .frequency = .daily } };
    const id = try runtime.create(definition, testBinding(), redaction);
    definition.recurrence.calendar.timezone = .@"Europe/Berlin";
    try runtime.update(id, 1, definition, testBinding(), redaction);
    var bytes: [persistence.max_store_bytes]u8 = undefined;
    const encoded = try persistence.encode(&bytes, &runtime.store);
    var restored = try persistence.decode(std.testing.allocator, encoded, .{ .max_items = 1, .max_projection_bytes = 8192 });
    defer restored.deinit();
    try std.testing.expectEqual(TimeZone.@"Asia/Shanghai", restored.find(id).?.created_timezone.?);
}

test "title-only edit must not replay a consumed timer occurrence" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("before", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    tasks.terminal = .{ .outcome = .completed };
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    definition.title = "after";
    try runtime.update(id, 1, definition, testBinding(), redaction);
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
}

test "pause and resume after clock rollback must not replay a consumed point" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("clock", "inspect");
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 200, .every_seconds = 60 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    tasks.terminal = .{ .outcome = .completed };
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    _ = try runtime.setEnabled(id, 1, false, testBinding(), redaction);
    effects.now = 150;
    _ = try runtime.setEnabled(id, 2, true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
}

test "consumed one-time schedules stay completed after editing and enabling" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("once", "inspect");
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    effects.now = 150;
    definition.title = "renamed";
    try runtime.update(id, 1, definition, testBinding(), redaction);
    try std.testing.expect(!try runtime.setEnabled(id, 2, true, testBinding(), redaction));
    try std.testing.expectEqual(Health.completed, runtime.store.find(id).?.health);
    try std.testing.expectEqual(@as(?u64, null), effects.armed_at);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
}

test "calendar edits and resume respect the consumed absolute boundary" {
    var effects: TestEffects = .{};
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("calendar", "inspect");
    definition.recurrence = .{ .calendar = .{ .start_at_unix_seconds = 200, .timezone = .UTC, .frequency = .daily } };
    const id = try runtime.create(definition, testBinding(), redaction);
    try std.testing.expectEqual(@as(u64, 1), try runtime.epoch(id));
    try std.testing.expectEqual(@as(u64, 1), try runtime.epoch(id));
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    definition.title = "renamed";
    try runtime.update(id, 1, definition, testBinding(), redaction);
    try std.testing.expectEqual(@as(?u64, 86600), effects.armed_at);
    _ = try runtime.setEnabled(id, 2, false, testBinding(), redaction);
    effects.now = 150;
    _ = try runtime.setEnabled(id, 3, true, testBinding(), redaction);
    try std.testing.expectEqual(@as(?u64, 86600), effects.armed_at);
    effects.now = 200;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(u64, 43), tasks.next_task_id);
    // An explicit rule change also cannot reuse an already consumed identity.
    definition.recurrence = .{ .interval = .{ .start_at_unix_seconds = 199, .every_seconds = 60 } };
    effects.now = 150;
    try runtime.update(id, 4, definition, testBinding(), redaction);
    try std.testing.expectEqual(@as(?u64, 259), effects.armed_at);
    try std.testing.expectEqual(@as(u64, 5), try runtime.epoch(id));
}

test "multiple weekdays admit only the latest due occurrence and keep the consumed boundary" {
    var effects: TestEffects = .{};
    effects.now = 1793606400 - 1;
    var tasks: TestTasks = .{};
    var runtime = try Runtime.init(std.testing.allocator, .{ .max_items = 1, .max_projection_bytes = 8192 }, .{ .timer = effects.timer(), .persistence = effects.persistence() });
    defer runtime.deinit();
    const redaction = testRedaction(&effects);
    var definition = testDefinition("weekdays", "inspect");
    definition.recurrence = .{ .calendar = .{ .start_at_unix_seconds = 1793606400, .timezone = .UTC, .frequency = .weekly, .days = 10 } };
    const id = try runtime.create(definition, testBinding(), redaction);
    _ = runtime.setBackgroundAvailable(true, testBinding(), redaction);
    try std.testing.expectEqual(@as(?u64, 1793692800), effects.armed_at);
    effects.now = 1793952000;
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    const item = runtime.store.find(id).?;
    try std.testing.expectEqual(@as(usize, 1), item.occurrence_count);
    try std.testing.expectEqual(@as(?u64, 1793865600), item.last_timer_planned_at_unix_seconds);
    try std.testing.expectEqual(@as(?u64, 1794297600), item.next_run_at_unix_seconds);
    tasks.terminal = .{ .outcome = .completed };
    _ = runtime.reconcileNoFail(testBinding(), redaction, tasks.effects());
    _ = try runtime.setEnabled(id, 1, false, testBinding(), redaction);
    effects.now = 1793692800;
    _ = try runtime.setEnabled(id, 2, true, testBinding(), redaction);
    try std.testing.expectEqual(@as(?u64, 1794297600), runtime.store.find(id).?.next_run_at_unix_seconds);
    testOnTimer(&runtime, testBinding(), redaction, tasks.effects());
    try std.testing.expectEqual(@as(usize, 1), runtime.store.find(id).?.occurrence_count);
}
