//! Product Task's sole ownership gateway to Agent Session.
//!
//! `Binding` owns the Product-side responsibility to return one Runtime slot.
//! `Access` is a linear, retained Session reference: it adds no allocation and
//! must be released exactly once. The wrapped Agent APIs keep their existing
//! allocation and ownership contracts.

const std = @import("std");
const agent = @import("metawork_agent_contract");

pub const BindingState = enum {
    owned,
    closed,
    released,
    relinquished,
    moved,
    fixture,
    abandoned,
};

/// Where an attached Session's message numbers sit in MetaWork's own.
///
/// Core numbers a Conversation from 1 and a compaction leaves that alone, but
/// a checkpoint carries only what a compaction kept: the Session restored from
/// it counts afresh, behind one message that holds the summary if there is
/// one. The positions MetaWork records only ever grow, so each restore works
/// out what the Session's numbers are short of. Kept with the binding and
/// never written to history, where a crash could apply it twice.
pub const ConversationNumbering = struct {
    /// What a MetaWork position is above the Session's own.
    offset: u64 = 0,
    /// The last position the restored checkpoint no longer holds as a message
    /// of its own. The Session cannot say: it reports none compacted.
    boundary: u64 = 0,
    /// The Conversation the restore gave back, counted in MetaWork's
    /// numbers. Zero for a Session that began empty.
    message_count: u64 = 0,

    pub const Recorded = struct {
        /// MetaWork's count when the checkpoint was exported: null for a
        /// checkpoint that never said, zero where there was none to restore.
        message_count: ?u64,
        /// The highest compact boundary the Task has observed.
        compact_boundary: u64,
        /// The highest position recorded by a Run the checkpoint holds.
        highest_position: u64,
    };

    /// The numbering of a Session just restored, which counts `restored`.
    pub fn afterRestore(recorded: Recorded, restored: u64) ConversationNumbering {
        if (recorded.message_count) |count| if (count >= restored) {
            const offset = count - restored;
            // A summary stands in for the last message it covers; without
            // one that message is simply gone. The boundary observed says
            // which it was. One that is neither belongs to another
            // compaction than the checkpoint's, so the message in question
            // is taken for a summary, which nothing can rewind to.
            return .{
                .offset = offset,
                .boundary = if (recorded.compact_boundary == offset) offset else @min(offset +| 1, count),
                .message_count = count,
            };
        };
        // The count is unknown, or lower than what is there, which no
        // compaction explains. Nothing the checkpoint holds can be placed,
        // and what comes next is numbered above all of it.
        const count = @max(restored, recorded.highest_position, recorded.message_count orelse 0);
        return .{
            .offset = count - restored,
            .boundary = count,
            .message_count = count,
        };
    }

    fn bounds(self: ConversationNumbering, session: agent.ConversationBounds) agent.ConversationBounds {
        return .{
            .message_count = self.offset +| session.message_count,
            .compact_boundary = if (session.compact_boundary == 0) self.boundary else self.offset +| session.compact_boundary,
        };
    }
};

const Owned = struct {
    runtime: agent.RuntimePort,
    session: agent.SessionPort,
};

pub const Binding = struct {
    owner: ?Owned,
    route_id: u64,
    binding_state: BindingState,
    numbering: ConversationNumbering = .{},

    pub fn open(
        runtime: agent.RuntimePort,
        options: agent.SessionOpenOptions,
    ) !Binding {
        const route = try runtime.createSessionRoute(options);
        return initRoute(runtime, route);
    }

    fn initRoute(runtime: agent.RuntimePort, route: agent.SessionRoute) Binding {
        std.debug.assert(route.id != 0);
        return .{
            .owner = .{
                .runtime = runtime,
                .session = route.session,
            },
            .route_id = route.id,
            .binding_state = .owned,
        };
    }

    fn initRestoreRoute(
        runtime: agent.RuntimePort,
        route: agent.SessionRestoreRoute,
    ) Restored {
        return .{
            .binding = initRoute(runtime, .{
                .id = route.id,
                .session = route.session,
            }),
            .report = route.report,
        };
    }

    pub fn state(self: *const Binding) BindingState {
        return self.binding_state;
    }

    pub fn routeId(self: *const Binding) u64 {
        return self.route_id;
    }

    pub fn stopEventDelivery(self: *const Binding) void {
        if (self.owner) |owner| owner.session.stopEventDelivery();
    }

    pub fn testFixture(route_id: u64) Binding {
        std.debug.assert(@import("builtin").is_test);
        std.debug.assert(route_id != 0);
        return .{
            .owner = null,
            .route_id = route_id,
            .binding_state = .fixture,
        };
    }

    pub fn markClosedForTest(self: *Binding) void {
        std.debug.assert(@import("builtin").is_test);
        std.debug.assert(self.binding_state == .fixture);
        self.binding_state = .closed;
    }

    pub fn markReleasedForTest(self: *Binding) void {
        std.debug.assert(@import("builtin").is_test);
        std.debug.assert(self.binding_state == .fixture);
        self.route_id = 0;
        self.binding_state = .released;
    }

    pub fn acquireAccess(self: *Binding) error{
        SessionClosing,
        RuntimeShuttingDown,
    }!Access {
        if (self.binding_state == .relinquished)
            return error.RuntimeShuttingDown;
        if (self.binding_state != .owned)
            return error.SessionClosing;
        const session = self.owner.?.session;
        if (!session.retainReference()) return error.SessionClosing;
        return .{ .session = session, .numbering = self.numbering };
    }

    /// Starts Agent close. Existing Access leases remain valid references and
    /// Agent close waits for all of them before returning.
    pub fn closeOutcome(
        self: *Binding,
        interruption: agent.ExternalInterruption,
    ) agent.CloseOutcome {
        std.debug.assert(self.binding_state == .owned);
        const outcome = self.owner.?.session.closeOutcome(interruption);
        switch (outcome) {
            .closed => self.binding_state = .closed,
            .failure => {},
        }
        return outcome;
    }

    /// Returns a successfully closed Session slot to Agent Runtime. Success
    /// invalidates the Session pointer and makes this Binding terminal.
    pub fn releaseClosed(self: *Binding) !void {
        std.debug.assert(self.binding_state == .closed);
        const value = self.owner.?;
        try value.runtime.releaseClosedSession(value.session);
        self.owner = null;
        self.route_id = 0;
        self.binding_state = .released;
    }

    /// Runtime shutdown owns final Session destruction. This is deliberately
    /// separate from ordinary close/release and permanently disables access.
    pub fn relinquishAfterRuntimeShutdown(self: *Binding) void {
        std.debug.assert(self.binding_state == .owned or
            self.binding_state == .closed);
        self.owner = null;
        self.route_id = 0;
        self.binding_state = .relinquished;
    }

    /// Last-resort Application teardown after Runtime.shutdown failed. Runtime
    /// still owns and destroys the slot during its own immediate deinit.
    pub fn abandonForRuntimeDeinit(self: *Binding) void {
        std.debug.assert(self.binding_state == .owned or
            self.binding_state == .closed);
        self.owner = null;
        self.route_id = 0;
        self.binding_state = .abandoned;
    }

    pub fn take(self: *Binding) Binding {
        std.debug.assert(self.binding_state == .owned or
            self.binding_state == .closed or
            self.binding_state == .fixture);
        const value = self.*;
        self.owner = null;
        self.route_id = 0;
        self.binding_state = .moved;
        return value;
    }
};

pub const Restored = struct {
    binding: Binding,
    report: agent.CheckpointRestoreReport,

    pub fn takeBinding(self: *Restored) Binding {
        return self.binding.take();
    }
};

pub fn restore(
    runtime: agent.RuntimePort,
    options: agent.SessionRestoreOptions,
) !Restored {
    const route = try runtime.restoreSessionRoute(options);
    return Binding.initRestoreRoute(runtime, route);
}

/// Linear retained Session capability. Copying an Access value is forbidden;
/// ownership is transferred only with `take`, and every live value must call
/// `deinit` exactly once.
///
/// Every Conversation position and count that crosses it is in MetaWork's
/// numbering, whichever Session is behind it.
pub const Access = struct {
    session: ?agent.SessionPort,
    numbering: ConversationNumbering,

    pub fn take(self: *Access) Access {
        const session = self.session orelse unreachable;
        self.session = null;
        return .{ .session = session, .numbering = self.numbering };
    }

    pub fn deinit(self: *Access) void {
        const session = self.session orelse unreachable;
        self.session = null;
        session.releaseReference();
    }

    fn get(self: *Access) agent.SessionPort {
        return self.session orelse unreachable;
    }

    pub fn refreshSkillCatalog(
        self: *Access,
        lease: *agent.CatalogLease,
        skill_policy: agent.SkillPolicyInput,
    ) !void {
        return self.get().refreshSkillCatalog(lease, skill_policy);
    }

    pub fn setModel(self: *Access, model: []const u8) !void {
        return self.get().setModel(model);
    }

    pub fn setReasoningEffort(self: *Access, effort: ?agent.ReasoningEffort) !void {
        return self.get().setReasoningEffort(effort);
    }

    pub fn clearSkillPolicy(self: *Access) !void {
        return self.get().clearSkillPolicy();
    }

    pub fn skillPolicyMatches(self: *Access, lease: *agent.CatalogLease, policy: agent.SkillPolicyInput) bool {
        return self.get().skillPolicyMatches(lease, policy);
    }

    pub fn updateMcpSelection(self: *Access, selection: ?*const agent.McpSelection) !void {
        return self.get().updateMcpSelection(selection);
    }

    pub fn captureRestoreInputs(self: *Access) !agent.SessionRestoreInputs {
        return self.get().captureRestoreInputs();
    }

    pub fn sessionState(self: *Access) agent.SessionState {
        return self.get().snapshot().state;
    }

    pub fn updatePermissionMode(self: *Access, expected: agent.PermissionMode, target: agent.PermissionMode) !agent.PermissionModeUpdate {
        return self.get().updatePermissionMode(expected, target);
    }

    pub fn conversationBounds(self: *Access) !agent.ConversationBounds {
        return self.numbering.bounds(try self.get().conversationBounds());
    }

    pub fn confirmSynced(self: *Access, content_id: []const u8) !agent.SyncConfirmation {
        return self.get().confirmSynced(content_id);
    }

    pub fn savedTurns(self: *Access, allocator: std.mem.Allocator, session_id: []const u8, from: u64) !?agent.SavedTurns {
        return self.get().savedTurns(allocator, session_id, from);
    }

    pub fn rewindToUserMessage(self: *Access, position: u64) !agent.RewindOutcome {
        if (position != 0 and position <= self.numbering.boundary)
            return .{ .refused = .{ .refusal = .compacted, .source = .host } };
        return self.get().rewindToUserMessage(position -| self.numbering.offset);
    }

    /// As the last step before the Run `prepared` begins.
    pub fn rewindForPreparedRun(self: *Access, prepared: u64, position: u64) !agent.RewindOutcome {
        if (position != 0 and position <= self.numbering.boundary)
            return .{ .refused = .{ .refusal = .compacted, .source = .host } };
        return self.get().rewindForPreparedRun(prepared, position -| self.numbering.offset);
    }

    pub fn setInstructions(self: *Access, instructions: agent.Instructions) !agent.InstructionsApplied {
        return self.get().setInstructions(instructions);
    }

    pub fn updateCredential(self: *Access, credential: []const u8) !void {
        return self.get().updateCredential(credential);
    }

    pub fn requestTermination(self: *Access, run_id: u64, signal: agent.TerminationSignal) !void {
        return self.get().requestTermination(run_id, signal);
    }

    pub fn prepareRun(self: *Access, input: agent.RunInput) !u64 {
        return self.get().prepareRun(input);
    }

    pub fn prepareRunWithReaders(
        self: *Access,
        input: agent.RunInput,
        image: ?agent.ImageGenerationRunInput,
        delivery: ?agent.FileDeliveryInput,
        mcp: ?agent.McpManageInput,
        video: ?agent.MediaJobInput,
        vision: ?agent.view_image.Input,
        office: ?agent.read_office.Input,
    ) !u64 {
        return self.get().prepareRunWithReaders(input, image, delivery, mcp, video, vision, office);
    }

    pub fn prepareRunWithSchedule(
        self: *Access,
        input: agent.RunInput,
        image: ?agent.ImageGenerationRunInput,
        delivery: ?agent.FileDeliveryInput,
        mcp: ?agent.McpManageInput,
        video: ?agent.MediaJobInput,
        audio: ?agent.MediaJobInput,
        vision: ?agent.view_image.Input,
        office: ?agent.read_office.Input,
        scheduled: ?agent.ScheduledTasksInput,
        memory: ?agent.ManageMemoryInput,
        knowledge: ?agent.search_knowledge.Input,
    ) !u64 {
        return self.get().prepareRunWithSchedule(input, image, delivery, mcp, video, audio, vision, office, scheduled, memory, knowledge);
    }

    pub fn answerScheduledTasks(self: *Access, run_id: u64, request_id: u64, succeeded: bool, bytes: []const u8) !void {
        return self.get().answerScheduledTasks(run_id, request_id, succeeded, bytes);
    }

    pub fn answerMemory(self: *Access, run_id: u64, request_id: u64, succeeded: bool, bytes: []const u8) !void {
        return self.get().answerMemory(run_id, request_id, succeeded, bytes);
    }

    pub fn answerPythonRuntime(self: *Access, run_id: u64, request_id: u64, outcome: agent.load_python_runtime.Outcome) !void {
        return self.get().answerPythonRuntime(run_id, request_id, outcome);
    }

    pub fn beginRunOutcome(self: *Access, run_id: u64) agent.BeginRunOutcome {
        return self.get().beginRunOutcome(run_id);
    }

    pub fn cancelPreparedRun(self: *Access, run_id: u64) !void {
        return self.get().cancelPreparedRun(run_id);
    }

    pub fn prepareCompact(self: *Access) !u64 {
        return self.get().prepareCompact();
    }

    pub fn cancelPreparedCompact(self: *Access, operation_id: u64) !void {
        return self.get().cancelPreparedCompact(operation_id);
    }

    pub fn executePreparedCompact(
        self: *Access,
        operation_id: u64,
    ) !agent.CompactTerminalResult {
        return self.get().executePreparedCompact(operation_id);
    }

    pub fn requestCompactCancellation(
        self: *Access,
        operation_id: u64,
        interruption: agent.ExternalInterruption,
    ) !void {
        return self.get().requestCompactCancellation(operation_id, interruption);
    }

    pub fn respondPermission(
        self: *Access,
        run_id: u64,
        request_id: u64,
        choice: agent.PermissionChoice,
    ) !void {
        return self.get().respondPermission(run_id, request_id, choice);
    }

    pub fn releaseUiUnanswered(self: *Access, run_id: u64, request_id: u64) !void {
        return self.get().releaseUiUnanswered(run_id, request_id);
    }

    pub fn cancelUiRequest(self: *Access, run_id: u64, request_id: u64) !void {
        return self.get().cancelUiRequest(run_id, request_id);
    }

    pub fn failUiRequestIdentityContract(self: *Access, run_id: u64) !void {
        return self.get().failUiRequestIdentityContract(run_id);
    }

    pub fn pendingObservation(self: *Access) agent.SessionPort.PendingObservation {
        return self.get().pendingObservation();
    }

    pub fn pendingUiObservation(
        self: *Access,
    ) ?agent.SessionPort.PendingUiObservation {
        return self.get().pendingUiObservation();
    }

    pub fn copyPendingUiRequest(
        self: *Access,
        allocator: std.mem.Allocator,
    ) !agent.PendingUiRequest {
        return self.get().copyPendingUiRequest(allocator);
    }

    pub fn answerHandoff(self: *Access, answer: agent.handoff.Answer) !agent.handoff.Result {
        return self.get().answerHandoff(answer);
    }

    pub fn exportCheckpoint(
        self: *Access,
        limits: agent.CheckpointLimits,
        sink: agent.CheckpointSink,
        expected_last_run_id: u64,
        expected_last_compact_id: u64,
        expected_model: []const u8,
    ) !agent.CheckpointOutcome {
        var outcome = try self.get().exportCheckpoint(
            limits,
            sink,
            expected_last_run_id,
            expected_last_compact_id,
            expected_model,
        );
        if (outcome == .success) {
            const description = &outcome.success.description;
            const exported = self.numbering.bounds(.{
                .message_count = description.message_count,
                .compact_boundary = description.compact_boundary,
            });
            description.message_count = exported.message_count;
            description.compact_boundary = exported.compact_boundary;
        }
        return outcome;
    }
};

test "moved and relinquished bindings are terminal" {
    var origin = Binding.testFixture(7);
    const taken = origin.take();
    try std.testing.expectEqual(BindingState.moved, origin.state());
    try std.testing.expectEqual(@as(u64, 0), origin.routeId());
    try std.testing.expectError(error.SessionClosing, origin.acquireAccess());
    try std.testing.expectEqual(BindingState.fixture, taken.state());
    try std.testing.expectEqual(@as(u64, 7), taken.routeId());

    var relinquished = Binding{
        .owner = null,
        .route_id = 0,
        .binding_state = .relinquished,
    };
    try std.testing.expectError(
        error.RuntimeShuttingDown,
        relinquished.acquireAccess(),
    );
}

test "a restored Session is numbered from what its checkpoint counted" {
    const Case = struct {
        recorded: ConversationNumbering.Recorded,
        restored: u64,
        expected: ConversationNumbering,
    };
    for ([_]Case{
        // Never compacted: Core counts what it counted.
        .{ .recorded = .{ .message_count = 6, .compact_boundary = 0, .highest_position = 5 }, .restored = 6, .expected = .{ .message_count = 6 } },
        // Fourteen messages, eight behind a summary, which is one message.
        .{ .recorded = .{ .message_count = 14, .compact_boundary = 8, .highest_position = 13 }, .restored = 7, .expected = .{ .offset = 7, .boundary = 8, .message_count = 14 } },
        // The same eight dropped with no summary in their place.
        .{ .recorded = .{ .message_count = 14, .compact_boundary = 8, .highest_position = 13 }, .restored = 6, .expected = .{ .offset = 8, .boundary = 8, .message_count = 14 } },
        // One message summarized leaves the count as it was, and only the
        // boundary says the first position is gone.
        .{ .recorded = .{ .message_count = 11, .compact_boundary = 1, .highest_position = 11 }, .restored = 11, .expected = .{ .boundary = 1, .message_count = 11 } },
        // The boundary observed belongs to another compaction, older or
        // newer: the message in question counts as the summary.
        .{ .recorded = .{ .message_count = 14, .compact_boundary = 2, .highest_position = 13 }, .restored = 7, .expected = .{ .offset = 7, .boundary = 8, .message_count = 14 } },
        .{ .recorded = .{ .message_count = 14, .compact_boundary = 12, .highest_position = 13 }, .restored = 7, .expected = .{ .offset = 7, .boundary = 8, .message_count = 14 } },
        // Nothing kept but the summary, and nothing kept at all.
        .{ .recorded = .{ .message_count = 4, .compact_boundary = 4, .highest_position = 3 }, .restored = 1, .expected = .{ .offset = 3, .boundary = 4, .message_count = 4 } },
        .{ .recorded = .{ .message_count = 4, .compact_boundary = 4, .highest_position = 3 }, .restored = 0, .expected = .{ .offset = 4, .boundary = 4, .message_count = 4 } },
        // No checkpoint to restore.
        .{ .recorded = .{ .message_count = 0, .compact_boundary = 8, .highest_position = 0 }, .restored = 0, .expected = .{} },
        // The count was never recorded, or is lower than what is there:
        // everything the checkpoint holds is below the boundary, and what
        // comes next is numbered above every position recorded.
        .{ .recorded = .{ .message_count = null, .compact_boundary = 0, .highest_position = 0 }, .restored = 7, .expected = .{ .boundary = 7, .message_count = 7 } },
        .{ .recorded = .{ .message_count = null, .compact_boundary = 0, .highest_position = 13 }, .restored = 7, .expected = .{ .offset = 6, .boundary = 13, .message_count = 13 } },
        .{ .recorded = .{ .message_count = 4, .compact_boundary = 0, .highest_position = 3 }, .restored = 7, .expected = .{ .boundary = 7, .message_count = 7 } },
        .{ .recorded = .{ .message_count = 4, .compact_boundary = 0, .highest_position = 13 }, .restored = 7, .expected = .{ .offset = 6, .boundary = 13, .message_count = 13 } },
        // The ends of the range, which no history should reach.
        .{ .recorded = .{ .message_count = std.math.maxInt(u64), .compact_boundary = 0, .highest_position = 0 }, .restored = 0, .expected = .{ .offset = std.math.maxInt(u64), .boundary = std.math.maxInt(u64), .message_count = std.math.maxInt(u64) } },
        .{ .recorded = .{ .message_count = 0, .compact_boundary = 0, .highest_position = std.math.maxInt(u64) }, .restored = 1, .expected = .{ .offset = std.math.maxInt(u64) - 1, .boundary = std.math.maxInt(u64), .message_count = std.math.maxInt(u64) } },
    }) |case| {
        const numbering = ConversationNumbering.afterRestore(case.recorded, case.restored);
        try std.testing.expectEqualDeep(case.expected, numbering);
        // What the Session reports next is the count it was restored with.
        const bounds = numbering.bounds(.{ .message_count = case.restored, .compact_boundary = 0 });
        try std.testing.expectEqual(numbering.message_count, bounds.message_count);
        try std.testing.expectEqual(numbering.boundary, bounds.compact_boundary);
    }
    // A compaction in the restored Session raises its own boundary.
    const numbering: ConversationNumbering = .{ .offset = 7, .boundary = 8, .message_count = 14 };
    const bounds = numbering.bounds(.{ .message_count = 9, .compact_boundary = 4 });
    try std.testing.expectEqual(@as(u64, 16), bounds.message_count);
    try std.testing.expectEqual(@as(u64, 11), bounds.compact_boundary);
}
