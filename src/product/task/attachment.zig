//! Process-only Task resource ownership and legal operation state.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const catalog_snapshot = @import("metawork_product_skill").catalog;
const agent_session = @import("product_task_agent_session");
const owned_execution = @import("product_task_execution_binding");
const recovery_job = @import("product_task_recovery_job");
const worker_lease = @import("product_task_worker_lease");
const instructions = @import("metawork_product_instructions").source;
const sharing = @import("product_task_sharing");

pub const DetachmentCause = enum {
    cold_start,
    released,
    session_poisoned,
};

pub const AttachedHealth = enum {
    available,
    session_poisoned,
};

/// Process-lifetime fact describing the MCP authority this Task's Session
/// received when it was created or when its latest Run replaced it. It is
/// projected to Renderer, but is not persisted and never contains server,
/// tool, or credential details.
pub const McpAuthority = enum {
    ready_with_selection,
    ready_without_selection,
    unavailable,
};

pub const LiveAttachment = struct {
    binding: agent_session.Binding,
    execution: owned_execution.OwnedTaskExecution,
    pinned_catalog: ?catalog_snapshot.Snapshot,
    health: AttachedHealth = .available,
    /// Process-local proof of the user instructions this Session's profile
    /// carries. A fresh or restored Session carries none, so this starts
    /// empty and the next Run installs the current files.
    instructions: ?instructions.Installed = null,
    /// Process-local proof of the memory section and the list of knowledge
    /// spaces this Session's profile carries (`sectionsKey`), null for
    /// neither. A fresh or restored Session carries none.
    sections_key: ?[32]u8 = null,
};

pub const ClosingAttachment = struct {
    live: LiveAttachment,
    /// Immutable main-thread routing fact retained until the closing Task has
    /// drained every event that was queued before Agent close completed.
    route_id: u64,
    /// `beginClosing` moves the linear Session owner here. Only the close
    /// worker may touch it until the main thread joins that worker.
    worker_binding: agent_session.Binding,
};

pub const Attachment = union(enum) {
    detached: DetachmentCause,
    attached: LiveAttachment,
    closing: ClosingAttachment,
};

pub const RestoreAttempt = struct {
    id: u64,
};

/// Typed permission accounting returned by AgentCore checkpoint restore.
/// This is runtime health state only: it is never persisted as a permission
/// rule and cannot be used to recreate or replay a prior response.
pub const RestorePermissionSummary = struct {
    restored_rules: u32 = 0,
    invalidated_rules: u32 = 0,
};

pub const ActiveOperation = union(enum) {
    none,
    run: u64,
    compact: u64,
    restore: RestoreAttempt,
};

/// The step of a Session close that failed: closing the Session, or
/// releasing it once closed.
pub const CloseFailure = struct { stage: enum { close, release }, err: anyerror };

pub const CloseCompletion = enum(u8) {
    none,
    running,
    closed,
    failed_reusable,
    failed_poisoned,
    failed_closing,
};

/// Main-thread identity only. Review jobs must not retain Task/Run pointers or leases.
pub const PermissionReviewIdentity = struct {
    task_id: u64,
    run_id: u64,
    run_generation: u64,
    execution_generation: u64,
    binding_epoch: u64,
    workspace_epoch: u64,
    route_id: u64,
    request_id: u64,
    policy_generation: u64,
    delegation_generation: u64,
};

pub const PermissionReviewState = struct {
    pub const Observation = struct {
        /// Boot-clock milliseconds when review began: the review's duration
        /// counts from here, whether or not anything is logged.
        started_ms: ?u64 = null,
        /// The same moment on the wall clock, published while the review
        /// runs so the card can say how long it has taken. Process-only.
        started_unix_ms: ?u64 = null,
        tool_namespace: ?agent.PermissionToolNamespace = null,
    };
    pub const Phase = enum { idle, reviewing, needs_user };
    /// `sensitive_location` and `unverifiable_target`: MetaWork's own policy
    /// leaves the request to a person without asking the reviewer.
    /// `reviewer_concern`: the reviewer said deny or needs_user, and the
    /// request went to a person with its reason. `rejection_limit`: only in
    /// records kept before every denial went to a person, when the third
    /// denial in a row of a Run did.
    pub const Cause = enum { unavailable, reviewer_concern, rejection_limit, context_incomplete, timeout, call_failed, invalid_response, capacity, input_changed, state_changed, sensitive_location, unverifiable_target };
    /// `superseded`: the request was answered or ended while the reviewer
    /// still held it, so the review no longer counts. Not a failure.
    pub const Outcome = enum { allow_once, deny, needs_user, failed, not_started, superseded };
    /// Tokens the review's model call reported.
    pub const Usage = struct {
        input_tokens: u64 = 0,
        output_tokens: u64 = 0,
        cache_read_input_tokens: u64 = 0,
        cache_creation_input_tokens: u64 = 0,
    };
    pub const Audit = struct {
        outcome: Outcome,
        cause: ?Cause = null,
        reason: [512]u8 = @splat(0),
        reason_len: usize = 0,
        /// How long the request was under review. Null when it never
        /// reached the reviewer (`not_started`) or no clock was available.
        duration_ms: ?u64 = null,
        /// Null unless the model replied; a reply that was no decision is
        /// still paid for.
        usage: ?Usage = null,

        pub fn reasonText(self: *const Audit) ?[]const u8 {
            return if (self.reason_len == 0) null else self.reason[0..self.reason_len];
        }
    };
    /// Reason must already have passed the Host text projection. Borrowed only
    /// for settle; the audit is copied only when the request resolves.
    pub const Explanation = struct {
        cause: Cause = .unavailable,
        /// With `reviewer_concern`: the reviewer's verdict was deny. The
        /// reviewer never denies on its own, so the request goes to a person
        /// all the same; the audit keeps the verdict.
        reviewer_denied: bool = false,
        reason: []const u8 = "",
        /// Measured by the caller, which holds the clock; kept only for a
        /// request that reached the reviewer.
        duration_ms: ?u64 = null,
        usage: ?Usage = null,
    };

    observation: Observation = .{},
    audit: ?Audit = null,
    generation: u64 = 1,
    exhausted: bool = false,
    phase: Phase = .idle,
    identity: ?PermissionReviewIdentity = null,
    settled_request_id: u64 = 0,
    cause: Cause = .unavailable,
    reason: [512]u8 = @splat(0),
    reason_len: usize = 0,

    pub fn invalidate(self: *PermissionReviewState) void {
        if (self.generation == std.math.maxInt(u64)) {
            self.exhausted = true;
        } else {
            self.generation += 1;
        }
        self.phase = .idle;
        self.observation = .{};
        self.identity = null;
        self.settled_request_id = 0;
        self.cause = .unavailable;
        std.crypto.secureZero(u8, &self.reason);
        self.reason_len = 0;
        if (self.audit) |*audit| std.crypto.secureZero(u8, &audit.reason);
        self.audit = null;
    }

    pub fn settle(self: *PermissionReviewState, request_id: u64, explanation: Explanation) void {
        if (self.phase == .needs_user and self.settled_request_id == request_id) return;
        // An audit belongs to the request it was made for: the one under
        // review, or the one already settled. A later request that reaches
        // a person without review starts with none of an earlier one's.
        const own = self.phase == .reviewing or self.settled_request_id == request_id;
        var audit = (if (own) self.audit else null) orelse Audit{ .outcome = if (self.phase == .reviewing) .failed else .not_started };
        audit.cause = explanation.cause;
        if (self.phase == .reviewing) {
            if (explanation.duration_ms) |value| audit.duration_ms = value;
            if (explanation.usage) |value| audit.usage = value;
        }
        if (explanation.cause == .reviewer_concern) {
            audit.outcome = if (explanation.reviewer_denied) .deny else .needs_user;
            if (explanation.reason.len <= audit.reason.len) {
                @memcpy(audit.reason[0..explanation.reason.len], explanation.reason);
                audit.reason_len = explanation.reason.len;
            }
        }
        self.invalidate();
        self.audit = audit;
        self.phase = .needs_user;
        self.settled_request_id = request_id;
        self.cause = explanation.cause;
        if (explanation.cause == .reviewer_concern and explanation.reason.len <= self.reason.len) {
            @memcpy(self.reason[0..explanation.reason.len], explanation.reason);
            self.reason_len = explanation.reason.len;
        }
    }

    /// The review audit a record of this request carries. `now_ms` is the
    /// boot clock the review's start was read from.
    pub fn auditFor(self: *const PermissionReviewState, run_id: u64, request_id: u64, now_ms: ?u64) ?Audit {
        return switch (self.phaseForRequest(run_id, request_id)) {
            .idle => null,
            .needs_user => self.audit orelse Audit{ .outcome = .failed, .cause = .state_changed },
            // The reviewer's own answer arrives with its audit already set.
            // Anything else ended the request first: the review is void.
            .reviewing => self.audit orelse Audit{
                .outcome = .superseded,
                .duration_ms = if (self.observation.started_ms) |start| if (now_ms) |now| now -| start else null else null,
            },
        };
    }

    /// The reviewer judged this request a deny and it went to a person, who
    /// may allow it once but not remember that allow for the Task.
    pub fn reviewerDenied(self: *const PermissionReviewState, run_id: u64, request_id: u64) bool {
        if (self.phaseForRequest(run_id, request_id) != .needs_user) return false;
        const audit = self.audit orelse return false;
        return audit.outcome == .deny;
    }

    pub fn matches(self: *const PermissionReviewState, identity: PermissionReviewIdentity) bool {
        return !self.exhausted and self.phase == .reviewing and
            self.identity != null and std.meta.eql(self.identity.?, identity) and
            self.generation == identity.delegation_generation;
    }

    /// Product UI request IDs are Task-wide and remain unique across Runs.
    /// A previous request's settled phase is never a status for a new card.
    pub fn phaseForRequest(self: *const PermissionReviewState, run_id: u64, request_id: u64) Phase {
        if (run_id == 0 or request_id == 0) return .idle;
        return switch (self.phase) {
            .idle => .idle,
            .reviewing => if (self.identity) |identity|
                if (identity.run_id == run_id and identity.request_id == request_id and self.matches(identity)) .reviewing else .idle
            else
                .idle,
            .needs_user => if (self.settled_request_id == request_id) .needs_user else .idle,
        };
    }
};

pub const State = struct {
    credential_update_failed: bool = false,
    credential_failed_generation: u64 = 0,
    credential_renewal_deferred: bool = false,
    attachment: Attachment = .{ .detached = .cold_start },
    /// Null until this process creates the Session or a Run replaces its
    /// selection; a cold restore has no fact until its first Run.
    mcp_authority: ?McpAuthority = null,
    /// Digest of the MCP membership the Session holds. Null means unknown:
    /// a restore yields the checkpoint's selection intersected with what the
    /// host passed, so the next Run replaces it whatever the digest.
    mcp_digest: ?[32]u8 = null,
    /// Main-thread projection retained across the old Session's close and a
    /// possible original restore. Workers receive only Agent-owned inputs.
    restore_catalog: ?catalog_snapshot.Snapshot = null,
    /// Same-process capability ceiling retained while an idle Session is released.
    /// Contains no execution credential or SDK Session handle.
    parked_capabilities: ?agent.SessionRestoreInputs = null,
    worker_leases: worker_lease.WorkerLeaseSet = .{},
    pending_ui_request_id: u64 = 0,
    pending_ui_order: u64 = 0,
    pending_ui_ranked: bool = false,
    /// Captured with pending_ui_order. Only read while its request/order matches.
    pending_ui_after_output_count: ?u32 = null,
    permission_review: PermissionReviewState = .{},
    active_run_id: u64 = 0,
    active_operation: ActiveOperation = .none,
    restore_job: ?*recovery_job.Job = null,
    last_restore_failure: ?recovery_job.Failure = null,
    /// Full AgentCore restore health is retained only in process memory. It is
    /// not a recovery admission fact and is never persisted or sent over the
    /// Renderer Bridge.
    last_restore_report: ?agent.CheckpointRestoreReport = null,
    last_restore_permission: ?RestorePermissionSummary = null,
    close_thread: ?std.Thread = null,
    close_completion: std.atomic.Value(CloseCompletion) = .init(.none),
    /// Where a close that failed stopped, and the error. The close worker
    /// writes it before it publishes `close_completion`; the owner thread
    /// reads it after the join.
    close_failure: ?CloseFailure = null,
    /// Admission closes immediately, while the Session close itself waits for
    /// the active operation and its checkpoint transaction to settle.
    close_requested: bool = false,
    close_failed: bool = false,
    /// Until when a message waits for the close under way, and whether that
    /// has passed (`Runtime.timeCloses`).
    close_due_unix_ms: ?u64 = null,
    close_overdue: bool = false,
    /// A restore rejected before attachment publication still has a real
    /// Session owner. Even a reusable close failure cannot install it.
    discarding_restore: bool = false,
    cancel_requested: bool = false,
    /// A shared Session is wanted for something else. It is let go first
    /// (holding.zig), and only then closed. Always null for a Task that
    /// shares nothing, like the two beside it.
    let_go: ?sharing.machine.LetGo = null,
    /// `let_go` was told to the shared conversation; its answer is awaited.
    let_go_sent: bool = false,
    /// AgentCore would not let go of the Session as it is now.
    let_go_refused: bool = false,
    pub fn attached(self: *State) ?*LiveAttachment {
        return switch (self.attachment) {
            .attached => |*value| value,
            .detached, .closing => null,
        };
    }

    pub fn attachedConst(self: *const State) ?*const LiveAttachment {
        return switch (self.attachment) {
            .attached => |*value| value,
            .detached, .closing => null,
        };
    }

    pub fn live(self: *State) ?*LiveAttachment {
        return switch (self.attachment) {
            .attached => |*value| value,
            .closing => |*value| &value.live,
            .detached => null,
        };
    }

    pub fn liveConst(self: *const State) ?*const LiveAttachment {
        return switch (self.attachment) {
            .attached => |*value| value,
            .closing => |*value| &value.live,
            .detached => null,
        };
    }

    pub fn acquireAccess(self: *State) !agent_session.Access {
        const value = self.attached() orelse return error.SessionClosing;
        return value.binding.acquireAccess();
    }

    pub fn hasAttachedSession(self: *const State) bool {
        return self.attachedConst() != null;
    }

    pub fn hasClosingSession(self: *const State) bool {
        return self.attachment == .closing;
    }

    pub fn execution(self: *State) ?*owned_execution.OwnedTaskExecution {
        const value = self.live() orelse return null;
        return &value.execution;
    }

    pub fn executionConst(self: *const State) ?*const owned_execution.OwnedTaskExecution {
        const value = self.liveConst() orelse return null;
        return &value.execution;
    }

    pub fn routeId(self: *const State) u64 {
        return switch (self.attachment) {
            .attached => |*value| value.binding.routeId(),
            .closing => |*value| value.route_id,
            .detached => 0,
        };
    }

    pub fn pinnedCatalog(self: *State) ?*catalog_snapshot.Snapshot {
        const value = self.live() orelse return null;
        return if (value.pinned_catalog) |*snapshot| snapshot else null;
    }

    pub fn pinnedCatalogConst(self: *const State) ?*const catalog_snapshot.Snapshot {
        const value = self.liveConst() orelse return null;
        return if (value.pinned_catalog) |*snapshot| snapshot else null;
    }

    pub fn beginClosing(self: *State) bool {
        var value = switch (self.attachment) {
            .attached => |value| value,
            .detached, .closing => return false,
        };
        const route_id = value.binding.routeId();
        const worker_binding = value.binding.take();
        self.attachment = .{ .closing = .{
            .live = value,
            .route_id = route_id,
            .worker_binding = worker_binding,
        } };
        self.permission_review.invalidate();
        return true;
    }

    /// Returns the close worker's exclusive owner slot. The main thread may
    /// select its address before spawn, but must not read or mutate it again
    /// until the close thread has been joined.
    pub fn closingWorkerBinding(self: *State) ?*agent_session.Binding {
        return switch (self.attachment) {
            .closing => |*value| &value.worker_binding,
            .detached, .attached => null,
        };
    }

    /// Returns the binding that remains after a close worker has been joined.
    /// Calling this while `close_thread` is live violates the ownership
    /// contract; the composition layer owns that join precondition.
    pub fn bindingAfterCloseJoin(self: *State) ?*agent_session.Binding {
        return switch (self.attachment) {
            .attached => |*value| &value.binding,
            .closing => |*value| &value.worker_binding,
            .detached => null,
        };
    }

    /// Runtime shutdown is a terminal fence: after the joined Binding has
    /// relinquished or abandoned its Session owner, no routing identity may
    /// continue to describe this closing attachment as live.
    pub fn clearClosingRouteAfterRuntimeShutdown(self: *State) void {
        switch (self.attachment) {
            .closing => |*value| value.route_id = 0,
            .detached, .attached => {},
        }
    }

    pub fn restoreCloseFailure(self: *State, health: AttachedHealth) void {
        var closing = switch (self.attachment) {
            .closing => |value| value,
            .detached, .attached => unreachable,
        };
        closing.live.binding = closing.worker_binding.take();
        closing.live.health = health;
        self.attachment = .{ .attached = closing.live };
    }

    pub fn detach(self: *State, cause: DetachmentCause) LiveAttachment {
        const value = switch (self.attachment) {
            .attached => |value| value,
            .closing => |value| closing: {
                std.debug.assert(self.close_thread == null);
                var closing_value = value;
                switch (closing_value.worker_binding.state()) {
                    .owned, .closed, .fixture => closing_value.live.binding =
                        closing_value.worker_binding.take(),
                    .released, .relinquished, .abandoned => {},
                    .moved => unreachable,
                }
                break :closing closing_value.live;
            },
            .detached => unreachable,
        };
        self.attachment = .{ .detached = cause };
        self.discarding_restore = false;
        self.permission_review.invalidate();
        return value;
    }
};

test "attachment and operation states exclude partial resource tuples" {
    try std.testing.expectEqual(@as(usize, 3), std.meta.fields(Attachment).len);
    try std.testing.expectEqual(@as(usize, 4), std.meta.fields(ActiveOperation).len);
    var state = State{};
    try std.testing.expect(!state.hasAttachedSession());
    try std.testing.expect(state.execution() == null);
    try std.testing.expectEqual(@as(u64, 0), state.routeId());
}

test "permission review invalidation never reuses a delegation generation" {
    var state = PermissionReviewState{};
    state.invalidate();
    try std.testing.expectEqual(@as(u64, 2), state.generation);
    state.phase = .needs_user;
    state.invalidate();
    try std.testing.expectEqual(@as(u64, 3), state.generation);
    try std.testing.expectEqual(.idle, state.phase);
    state.generation = std.math.maxInt(u64);
    state.invalidate();
    try std.testing.expect(state.exhausted);
    try std.testing.expect(state.identity == null);
}

test "permission review first settlement keeps its reason and invalidation scrubs it" {
    var state = PermissionReviewState{};
    state.settle(9, .{ .cause = .reviewer_concern, .reason = "需要确认目标。" });
    const generation = state.generation;
    state.settle(9, .{ .cause = .timeout });
    try std.testing.expectEqual(generation, state.generation);
    try std.testing.expectEqual(.reviewer_concern, state.cause);
    try std.testing.expectEqualStrings("需要确认目标。", state.reason[0..state.reason_len]);
    try std.testing.expectEqual(.idle, state.phaseForRequest(1, 10));
    state.invalidate();
    try std.testing.expectEqual(@as(usize, 0), state.reason_len);
    for (state.reason) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    state.settle(10, .{ .cause = .timeout, .reason = "Must not publish this as a model concern" });
    try std.testing.expectEqual(@as(usize, 0), state.reason_len);
}

test "a request answered while the reviewer holds it records the review as superseded, with its time" {
    const Outcome = PermissionReviewState.Outcome;
    const Cause = PermissionReviewState.Cause;
    var state = PermissionReviewState{};
    state.phase = .reviewing;
    state.identity = .{ .task_id = 1, .run_id = 7, .run_generation = 1, .execution_generation = 1, .binding_epoch = 1, .workspace_epoch = 1, .route_id = 1, .request_id = 1, .policy_generation = 1, .delegation_generation = state.generation };
    state.observation = .{ .started_ms = 1_000, .started_unix_ms = 1_700_000_000_000 };
    const superseded = state.auditFor(7, 1, 4_250).?;
    try std.testing.expectEqual(Outcome.superseded, superseded.outcome);
    try std.testing.expectEqual(@as(?Cause, null), superseded.cause);
    try std.testing.expectEqual(@as(?u64, 3_250), superseded.duration_ms);
    try std.testing.expect(superseded.usage == null and superseded.reasonText() == null);
    try std.testing.expectEqual(@as(?u64, null), state.auditFor(7, 1, null).?.duration_ms);
    // The reviewer's own answer keeps the audit it set.
    state.audit = .{ .outcome = .deny, .duration_ms = 900, .usage = .{ .input_tokens = 3 } };
    try std.testing.expectEqual(Outcome.deny, state.auditFor(7, 1, 4_250).?.outcome);
    try std.testing.expectEqual(@as(?u64, 900), state.auditFor(7, 1, 4_250).?.duration_ms);
    state.audit = null;
    // A handover keeps what was measured; a request never reviewed has none.
    state.settle(1, .{ .cause = .timeout, .duration_ms = 60_000, .usage = .{ .output_tokens = 2 } });
    const failed = state.auditFor(7, 1, 99_000).?;
    try std.testing.expectEqual(Outcome.failed, failed.outcome);
    try std.testing.expectEqual(@as(?u64, 60_000), failed.duration_ms);
    try std.testing.expectEqual(@as(u64, 2), failed.usage.?.output_tokens);
    var idle = PermissionReviewState{};
    idle.settle(2, .{ .cause = .sensitive_location, .duration_ms = 5 });
    try std.testing.expectEqual(Outcome.not_started, idle.audit.?.outcome);
    try std.testing.expect(idle.audit.?.duration_ms == null and idle.audit.?.usage == null);
}

test "a request handed to a person without review never takes an earlier request's audit" {
    var state = PermissionReviewState{};
    // Request 1 was reviewed and handed over, then answered: its audit stays
    // behind with the settled phase.
    state.settle(1, .{ .cause = .reviewer_concern, .reason = "Confirm.", .duration_ms = 3_000, .usage = .{ .input_tokens = 9 } });
    try std.testing.expectEqual(PermissionReviewState.Outcome.needs_user, state.audit.?.outcome);
    state.settle(1, .{});
    // Request 2 goes straight to a person (a sensitive read).
    state.settle(2, .{ .cause = .sensitive_location });
    const audit = state.audit.?;
    try std.testing.expectEqual(PermissionReviewState.Outcome.not_started, audit.outcome);
    try std.testing.expectEqual(@as(?PermissionReviewState.Cause, .sensitive_location), audit.cause);
    try std.testing.expect(audit.duration_ms == null and audit.usage == null and audit.reasonText() == null);
}

test "permission review projection is bound to the current request and live identity" {
    var state = PermissionReviewState{};
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 1));
    state.phase = .reviewing;
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 1));
    state.identity = .{ .task_id = 1, .run_id = 7, .run_generation = 1, .execution_generation = 1, .binding_epoch = 1, .workspace_epoch = 1, .route_id = 1, .request_id = 1, .policy_generation = 1, .delegation_generation = state.generation };
    try std.testing.expectEqual(.reviewing, state.phaseForRequest(7, 1));
    try std.testing.expectEqual(.idle, state.phaseForRequest(8, 1));
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 2));
    state.generation += 1;
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 1));
    state.settle(1, .{});
    try std.testing.expectEqual(.needs_user, state.phaseForRequest(7, 1));
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 2));
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 0));
    try std.testing.expectEqual(.idle, state.phaseForRequest(0, 1));
    state.invalidate();
    try std.testing.expectEqual(.idle, state.phaseForRequest(7, 1));
}
