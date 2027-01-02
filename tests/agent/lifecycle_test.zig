const fixture = @import("lifecycle_fixture");
const builtin = @import("builtin");

/// A Session belongs to a Task, and these tests do not model one. The values
/// are therefore fixed and nonzero: zero is invalid by construction on the
/// acceptance path, so a test opening a Session at Task 0 would be exercising
/// a state Product never produces.
const test_task_id: u64 = 1;
const test_binding_epoch: u64 = 1;
const std = fixture.std;
const lifecycle = fixture.lifecycle;
const product_control_executor = fixture.product_control_executor;
const sdk = fixture.sdk;
const wire = fixture.wire;
const textChunk = fixture.textChunk;
const Plan = fixture.Plan;
const fake_core = &fixture.fake_core;
const diagnostic = fixture.diagnostic;
const runtimeDestroy = fixture.runtimeDestroy;
const bufferRelease = fixture.bufferRelease;
const fake_api = fixture.fake_api;
const openSession = fixture.openSession;
const unavailableEventConsumer = fixture.unavailableEventConsumer;
const registerTestComposition = fixture.registerTestComposition;
const submitSession = fixture.submitSession;
const cancelSession = fixture.cancelSession;
const closeSession = fixture.closeSession;
const takeTestTerminal = fixture.takeTestTerminal;
const shutdownTestComposition = fixture.shutdownTestComposition;

test "Runtime passes the absolute state directory to AgentCore create" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    fake_core.expected_state_dir = path;
    defer fake_core.expected_state_dir = null;
    try std.testing.expectError(error.InvalidLimits, createTestRuntime(.{ .max_sessions = 1, .state_dir = "relative" }));
    const runtime = try createTestRuntime(.{ .max_sessions = 1, .state_dir = path });
    defer runtime.deinit();
    try runtime.shutdown();
}

test "Runtime passes the shared sessions beside the state directory, or neither of their settings" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const directory = try std.fs.path.join(std.testing.allocator, &.{ path, "sessions" });
    defer std.testing.allocator.free(directory);
    const shared: lifecycle.SharedSessions = .{ .directory = directory, .writer_product = "metawork", .write_patterns = &.{"/shared/sessions/**"} };
    fake_core.expected_state_dir = path;
    fake_core.expected_shared_sessions = shared;
    defer {
        fake_core.expected_state_dir = null;
        fake_core.expected_shared_sessions = null;
    }
    const runtime = try createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = shared });
    defer runtime.deinit();
    try runtime.shutdown();
    // The fake Core refuses the other settings, so each reached it as given.
    try std.testing.expectError(error.CoreCallFailed, createTestRuntime(.{ .max_sessions = 1, .state_dir = path }));
    fake_core.expected_shared_sessions = null;
    try std.testing.expectError(error.CoreCallFailed, createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = shared }));
    try std.testing.expectError(error.InvalidLimits, createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = .{ .directory = "relative", .writer_product = "metawork", .write_patterns = &.{"/shared/sessions/**"} } }));
    try std.testing.expectError(error.InvalidLimits, createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = .{ .directory = directory, .writer_product = "", .write_patterns = &.{"/shared/sessions/**"} } }));
    // Without every rule that closes the directory there is no Runtime.
    try std.testing.expectError(error.InvalidLimits, createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = .{ .directory = directory, .writer_product = "metawork", .write_patterns = &.{} } }));
    try std.testing.expectError(error.SharedSessionsUncovered, createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = .{ .directory = directory, .writer_product = "metawork", .write_patterns = &.{ "/shared/sessions/**", "//server/share/sessions/**" } } }));
}

test "a turn that is saved keeps its Session when only the title and the like could not be written" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const directory = try std.fs.path.join(std.testing.allocator, &.{ path, "sessions" });
    defer std.testing.allocator.free(directory);
    const shared: lifecycle.SharedSessions = .{ .directory = directory, .writer_product = "metawork", .write_patterns = &.{"/shared/sessions/**"} };
    fake_core.expected_state_dir = path;
    fake_core.expected_shared_sessions = shared;
    defer {
        fake_core.expected_state_dir = null;
        fake_core.expected_shared_sessions = null;
    }
    const runtime = try createTestRuntime(.{ .max_sessions = 8, .state_dir = path, .shared_sessions = shared });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const Case = struct { outcome: u32, failure: u32 = wire.TRANSCRIPT_ERROR_NONE, usable: bool, copy: @FieldType(lifecycle.TerminalResult, "saved_copy") = .none };
    for ([_]Case{
        .{ .outcome = wire.TRANSCRIPT_OUTCOME_WRITTEN, .usable = true, .copy = .{ .written = null } },
        .{ .outcome = wire.TRANSCRIPT_OUTCOME_WRITTEN, .failure = wire.TRANSCRIPT_ERROR_NO_SPACE, .usable = true, .copy = .{ .written = .no_space } },
        .{ .outcome = wire.TRANSCRIPT_OUTCOME_FAILED, .failure = wire.TRANSCRIPT_ERROR_NO_SPACE, .usable = true, .copy = .{ .failed = .no_space } },
        // What makes no sense is refused as before.
        .{ .outcome = wire.TRANSCRIPT_OUTCOME_FAILED, .usable = false },
        .{ .outcome = wire.TRANSCRIPT_OUTCOME_NONE, .failure = wire.TRANSCRIPT_ERROR_NO_SPACE, .usable = false },
        .{ .outcome = 42, .usable = false },
    }) |case| {
        errdefer std.debug.print("outcome {d}, error {d}\n", .{ case.outcome, case.failure });
        const expected: lifecycle.SessionState = if (case.usable) .idle else .poisoned;
        const failure: ?lifecycle.TerminalFailure = if (case.usable) null else .dependency_contract;
        // A Run, and one more after it.
        {
            const session = try fixture.openSavedSession(runtime, "0123456789abcdef01234501".*);
            fake_core.transcript = .{ .outcome = case.outcome, .failure = case.failure };
            for (0..if (case.usable) 2 else 1) |_| {
                const run_id = try session.prepareRun(.{ .text = "go on" });
                var run = try session.beginRun(run_id);
                var terminal = run.execute();
                run.deinit();
                defer terminal.deinit();
                try std.testing.expectEqual(failure, terminal.failure);
                try std.testing.expectEqualDeep(case.copy, terminal.saved_copy);
                try std.testing.expectEqual(expected, session.snapshot().state);
            }
            try closeSession(session, .session_close);
            try runtime.releaseClosedSession(session);
        }
        // A compaction, and one more after it.
        {
            const session = try fixture.openSavedSession(runtime, "0123456789abcdef01234502".*);
            for (0..if (case.usable) 2 else 1) |_| {
                var terminal = try session.executePreparedCompact(try session.prepareCompact());
                defer terminal.deinit();
                try std.testing.expectEqual(failure, terminal.failure);
                try std.testing.expectEqualDeep(case.copy, terminal.saved_copy);
                try std.testing.expectEqual(expected, session.snapshot().state);
            }
            try closeSession(session, .session_close);
            try runtime.releaseClosedSession(session);
        }
    }
}

test "what is saved is told where no checkpoint is, from memory alone" {
    fake_core.reset();
    defer fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const directory = try std.fs.path.join(std.testing.allocator, &.{ path, "sessions" });
    defer std.testing.allocator.free(directory);
    const shared: lifecycle.SharedSessions = .{ .directory = directory, .writer_product = "metawork", .write_patterns = &.{"/shared/sessions/**"} };
    fake_core.expected_state_dir = path;
    fake_core.expected_shared_sessions = shared;
    const runtime = try createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = shared });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    // Asks for the Session while its checkpoint is written. The version and
    // the count go together because nobody gets it before both are told.
    const Meanwhile = struct {
        session: *lifecycle.Session,
        result: lifecycle.CheckpointSinkWriteResult,
        asked: usize = 0,
        kept: bool = true,

        fn write(context: ?*anyopaque, _: []const u8) lifecycle.CheckpointSinkWriteResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.asked += 1;
            if (self.session.prepareRun(.{ .text = "too soon" })) |_| {
                self.kept = false;
            } else |err| if (err != error.SessionNotIdle) {
                self.kept = false;
            }
            // Nor is it handed to anybody.
            if (self.session.answerHandoff(.{ .prepare_yield = null })) |_| {
                self.kept = false;
            } else |err| if (err != error.SessionNotIdle) {
                self.kept = false;
            }
            return self.result;
        }
    };
    const written = "{\"persisting\":true,\"last_outcome\":\"written\",\"last_error\":null,\"content_id\":\"9:a:b\"}";
    for ([_]struct { name: []const u8, status: u32 = wire.STATUS_RESOURCE_LIMIT, sink: lifecycle.CheckpointSinkWriteResult = .ok, described: []const u8 = written, told: bool = false }{
        .{ .name = "too long for a checkpoint", .told = true },
        .{ .name = "nothing to write the checkpoint to", .status = wire.STATUS_OK, .sink = .io_failed, .told = true },
        // The Conversation is there. Only its title and the like are not.
        .{ .name = "without meta.json", .described = "{\"persisting\":true,\"last_outcome\":\"written\",\"last_error\":\"no_space\",\"content_id\":\"9:a:b\"}", .told = true },
        .{ .name = "it was called off", .status = wire.STATUS_OK, .sink = .cancelled },
        .{ .name = "it was not saved", .described = "{\"persisting\":true,\"last_outcome\":\"failed\",\"last_error\":\"no_space\",\"content_id\":\"9:a:b\"}" },
        .{ .name = "the Session saves nothing", .described = "{\"persisting\":false,\"last_outcome\":\"none\",\"last_error\":null,\"content_id\":null}" },
        .{ .name = "the version has no name", .described = "{\"persisting\":true,\"last_outcome\":\"written\",\"last_error\":null,\"content_id\":null}" },
        .{ .name = "AgentCore does not say", .described = "null" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        const session = try fixture.openSavedSession(runtime, "0123456789abcdef01234501".*);
        fake_core.transcript = .{ .outcome = wire.TRANSCRIPT_OUTCOME_WRITTEN, .failure = wire.TRANSCRIPT_ERROR_NONE };
        fake_core.described_transcript = case.described;
        const run_id = try session.prepareRun(.{ .text = "go on" });
        var run = try session.beginRun(run_id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expectEqual(null, terminal.failure);

        if (case.status != wire.STATUS_OK) fake_core.forceNextCheckpointExportStatus(case.status);
        var meanwhile: Meanwhile = .{ .session = session, .result = case.sink };
        var outcome = try session.exportCheckpoint(checkpoint_test_limits, .{ .context = &meanwhile, .write_fn = Meanwhile.write }, run_id, 0, "fixture-model");
        defer outcome.deinit();
        // Where AgentCore got as far as writing one.
        try std.testing.expectEqual(@as(usize, @intFromBool(case.status == wire.STATUS_OK)), meanwhile.asked);
        try std.testing.expect(meanwhile.kept);
        // The file is not read for it, however the export went: that may not
        // come back, and the next message waits for this. AgentCore here takes
        // no such call.
        try std.testing.expectEqual(.idle, session.snapshot().state);
        const failure = &outcome.failure;
        try std.testing.expectEqual(.reusable, failure.disposition);
        try std.testing.expectEqual(case.told, failure.saved_version != null);
        if (failure.saved_version) |*version| {
            try std.testing.expectEqualStrings("9:a:b", version.content_id.slice());
            try std.testing.expectEqual(2, version.count);
        }
        try closeSession(session, .session_close);
        try runtime.releaseClosedSession(session);
        // What its Run told would keep the queue's one place for a Session from
        // the next one, whose Run waits for it.
        while (runtime.takeEvent()) |event| {
            var owned = event;
            owned.deinit();
        }
    }
}

test "a saved Session is made or gone on with only after AgentCore says it was not deleted" {
    fake_core.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const directory = try std.fs.path.join(std.testing.allocator, &.{ path, "sessions" });
    defer std.testing.allocator.free(directory);
    const shared: lifecycle.SharedSessions = .{ .directory = directory, .writer_product = "metawork", .write_patterns = &.{"/shared/sessions/**"} };
    fake_core.expected_state_dir = path;
    fake_core.expected_shared_sessions = shared;
    defer {
        fake_core.expected_state_dir = null;
        fake_core.expected_shared_sessions = null;
    }
    const runtime = try createTestRuntime(.{ .max_sessions = 1, .state_dir = path, .shared_sessions = shared });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const id = "0123456789abcdef01234501".*;
    const Source = struct {
        reads: usize = 0,
        fn read(context: ?*anyopaque, _: []u8) lifecycle.CheckpointSourceReadResult {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.reads += 1;
            return .eof;
        }
    };
    for ([_]struct { @FieldType(fixture.FakeCore, "saved_session"), ?anyerror, anyerror }{
        .{ .deleted, error.SavedSessionDeleted, error.SavedSessionDeleted },
        // Nothing is opened on a guess.
        .{ .unanswered, error.RestoreBusy, error.RestoreBusy },
        // A new one need not be there. One that was saved is not made again.
        .{ .missing, null, error.SavedSessionRefused },
    }) |case| {
        errdefer std.debug.print("AgentCore says: {t}\n", .{case[0]});
        fake_core.saved_session = case[0];
        const created = fake_core.session_created;
        if (case[1]) |expected| {
            try std.testing.expectError(expected, fixture.openSavedSession(runtime, id));
            try std.testing.expectEqual(created, fake_core.session_created);
        } else {
            const session = try fixture.openSavedSession(runtime, id);
            try closeSession(session, .session_close);
            try runtime.releaseClosedSession(session);
        }
        var source: Source = .{};
        try std.testing.expectError(case[2], runtime.restoreSessionRoute(.{
            .session = fixture.savedSessionOptions(.{ .resume_checkpoint = .saved_before }),
            .checkpoint_limits = checkpoint_test_limits,
            .source = .{ .context = &source, .read_fn = Source.read },
            .expectation = .{ .logical_session_id = &id, .checkpoint_generation = 1, .last_run_id = 0, .last_compact_id = 0, .model = "fixture-model" },
        }));
        try std.testing.expectEqual(0, source.reads);
    }
    // One that never was saved need not be there, but was not deleted either.
    for ([_]@TypeOf(fake_core.saved_session){ .missing, .deleted }) |said| {
        fake_core.saved_session = said;
        var source: Source = .{};
        const restored = runtime.restoreSessionRoute(.{
            .session = fixture.savedSessionOptions(.{ .resume_checkpoint = .never_saved }),
            .checkpoint_limits = checkpoint_test_limits,
            .source = .{ .context = &source, .read_fn = Source.read },
            .expectation = .{ .logical_session_id = &id, .checkpoint_generation = 1, .last_run_id = 0, .last_compact_id = 0, .model = "fixture-model" },
        });
        // It gets past that, to a checkpoint with nothing in it.
        if (restored) |_| return error.TestUnexpectedResult else |err| {
            try std.testing.expectEqual(said == .deleted, err == error.SavedSessionDeleted);
            try std.testing.expect(err != error.SavedSessionRefused);
        }
    }
    try std.testing.expectEqual(8, fake_core.occupancy_calls);

    // Where the shared directory was used and is not there, nothing is begun.
    fake_core.saved_session = .missing;
    const created = fake_core.session_created;
    for ([_]lifecycle.SavedSession{ .{ .create = id }, .{ .resume_checkpoint = .never_saved } }) |saved| {
        var session_options = fixture.savedSessionOptions(saved);
        session_options.shared_directory_used = true;
        var source: Source = .{};
        try std.testing.expectError(error.SharedDirectoryMissing, if (saved == .create) created: {
            break :created if (runtime.createSession(session_options)) |_| {} else |err| err;
        } else restored: {
            break :restored if (runtime.restoreSessionRoute(.{
                .session = session_options,
                .checkpoint_limits = checkpoint_test_limits,
                .source = .{ .context = &source, .read_fn = Source.read },
                .expectation = .{ .logical_session_id = &id, .checkpoint_generation = 1, .last_run_id = 0, .last_compact_id = 0, .model = "fixture-model" },
            })) |_| {} else |err| err;
        });
        try std.testing.expectEqual(0, source.reads);
    }
    try std.testing.expectEqual(created, fake_core.session_created);
}

test "canonical Core accepts Agent abort from its starting callback" {
    const Consumer = struct {
        runtime: *lifecycle.Runtime = undefined,
        session: *lifecycle.Session = undefined,
        starting: bool = false,
        fn notify(context: ?*anyopaque) lifecycle.EventReadyNotification {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            while (self.runtime.takeEvent()) |value| {
                var event = value;
                defer event.deinit();
                if (event.event.value == .known and event.event.value.known == .run_state and
                    event.event.value.known.run_state.phase == .starting)
                {
                    self.starting = true;
                    self.session.requestTermination(event.run_id, .{ .interrupted = .user_cancel }) catch unreachable;
                }
            }
            return .scheduled;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var consumer: Consumer = .{};
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1, .event_ready_notifier = .{ .context = &consumer, .notify_fn = Consumer.notify } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    consumer.runtime = runtime;
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = .{ .target = .{ .provider_id = "canonical-fixture", .protocol = .anthropic_messages, .base_url = "http://127.0.0.1:1/v1/messages", .model = "claude-sonnet-4-20250514" }, .credential = "synthetic-unused-key" },
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
    });
    consumer.session = session;
    const id = try session.prepareRun(.{ .text = "Cancel at admission before any provider request." });
    var run = try session.beginRun(id);
    var terminal = run.execute();
    run.deinit();
    defer terminal.deinit();
    try std.testing.expect(consumer.starting);
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(.ok, terminal.abort_status.?);
    try std.testing.expectEqual(.aborted, terminal.stop_reason.?);
    try std.testing.expectEqual(.reusable, terminal.session_disposition_at_completion);
    try session.close(.session_close);
}

test "Agent owns output pairing while accepting unframed text gaps and continued tails" {
    const begin = "{\"output_segment_begin\":{\"index\":8,\"turn\":1,\"group\":3}}";
    const text = "{\"text_chunk\":\"ok\"}";
    const continued = "{\"output_segment_end\":{\"index\":8,\"turn\":1,\"group\":3,\"disposition\":\"continued\",\"bytes\":2}}";
    const bad_end = "{\"output_segment_end\":{\"index\":8,\"turn\":1,\"group\":3,\"disposition\":\"final\",\"bytes\":1}}";
    const jump = "{\"output_segment_begin\":{\"index\":99,\"turn\":2,\"group\":5}}";
    const final = "{\"output_segment_end\":{\"index\":99,\"turn\":2,\"group\":5,\"disposition\":\"final\",\"bytes\":0}}";
    for ([_]struct { events: []const []const u8, valid: bool }{
        .{ .events = &.{ text, begin, text, continued }, .valid = true },
        .{ .events = &.{ begin, text, continued, jump, final }, .valid = true },
        .{ .events = &.{ begin, text, bad_end }, .valid = false },
        .{ .events = &.{bad_end}, .valid = false },
        .{ .events = &.{ begin, begin }, .valid = false },
        .{ .events = &.{ begin, text, continued, begin }, .valid = false },
    }) |case| {
        fake_core.reset();
        fake_core.setNextPlan(.controlled);
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "output boundary" });
        var work = ImageRunWork{ .session = session, .id = id };
        {
            const thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
            defer thread.join();
            defer fake_core.releaseControlled();
            fake_core.waitRunEntered();
            const identity = imageIdentity(session, id);
            var reply: u32 = wire.EVENT_CONTINUE;
            for (case.events) |event| {
                reply = lifecycle.Session.onEvent(session, &identity, sdk.bytesView(event));
                if (reply == wire.EVENT_FATAL) break;
            }
            try std.testing.expectEqual(if (case.valid) wire.EVENT_CONTINUE else wire.EVENT_FATAL, reply);
        }
        var terminal = work.result.?;
        defer terminal.deinit();
        try std.testing.expectEqual(if (case.valid) @as(?lifecycle.TerminalFailure, null) else .dependency_contract, terminal.failure);
        try std.testing.expectEqual(if (case.valid) lifecycle.SessionDisposition.reusable else .poisoned, terminal.session_disposition_at_completion);
        try session.close(.session_close);
    }
}

test "Agent checks only the promised terminal and fatal return invariants" {
    for ([_]Plan{ .terminal_missing, .terminal_duplicate, .terminal_poisoned, .terminal_abort_mismatch, .fatal_returned_ok, .max_turns, .tool_loop }) |plan| {
        fake_core.reset();
        fake_core.setNextPlan(plan);
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "finite terminal checks" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        const valid = plan == .max_turns or plan == .tool_loop;
        try std.testing.expect(terminal.coreWasInvoked());
        try std.testing.expectEqual(if (valid) @as(?lifecycle.TerminalFailure, null) else .dependency_contract, terminal.failure);
        try std.testing.expectEqual(if (valid) lifecycle.SessionDisposition.reusable else .poisoned, terminal.session_disposition_at_completion);
        try session.close(.session_close);
    }
}

test "an environment fault without a tool or a code is ignored and the Session stays usable" {
    const Case = struct { event: []const u8, kept: bool };
    for ([_]Case{
        .{ .event = "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"spawn_failed\",\"detail\":\"gone\",\"count\":3,\"limit\":3}}", .kept = true },
        .{ .event = "{\"environment_fault\":{\"tool\":\"\",\"code\":\"spawn_failed\",\"detail\":\"gone\",\"count\":3,\"limit\":3}}", .kept = false },
        .{ .event = "{\"environment_fault\":{\"tool\":\"Bash\",\"code\":\"\",\"detail\":\"gone\",\"count\":3,\"limit\":3}}", .kept = false },
    }) |case| {
        fake_core.reset();
        fake_core.setNextPlan(.tool_loop);
        fake_core.tool_loop_fault = case.event;
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "environment breaker" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, null), terminal.failure);
        try std.testing.expectEqual(@as(?lifecycle.StopReason, .tool_loop), terminal.stop_reason);
        try std.testing.expectEqual(lifecycle.SessionDisposition.reusable, terminal.session_disposition_at_completion);
        if (case.kept) {
            const fault = terminal.environment_fault orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("Bash", fault.toolName());
            try std.testing.expectEqualStrings("spawn_failed", fault.codeName());
            try std.testing.expect(fault.tripped());
        } else try std.testing.expectEqual(@as(?lifecycle.EnvironmentFault, null), terminal.environment_fault);

        // The Session takes the next Run.
        fake_core.setSessionPlan(.immediate);
        const next_id = try session.prepareRun(.{ .text = "after the breaker" });
        var next = try session.beginRun(next_id);
        var next_terminal = next.execute();
        next.deinit();
        defer next_terminal.deinit();
        try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, null), next_terminal.failure);
        try std.testing.expectEqual(@as(?lifecycle.StopReason, .end_turn), next_terminal.stop_reason);
        try std.testing.expectEqual(@as(?lifecycle.EnvironmentFault, null), next_terminal.environment_fault);
        try session.close(.session_close);
    }
}

test "admitted reusable errors confirm Session health once and BUSY stays reusable" {
    for ([_]u32{ wire.STATUS_OK, wire.STATUS_BUSY, wire.STATUS_RESOURCE_LIMIT }) |status| {
        for ([_]bool{ false, true }) |poisoned| {
            fake_core.reset();
            fake_core.setNextPlan(.resource_limit);
            var gate = fixture.CallbackSignal{};
            gate.markFinished();
            fake_core.admission_gate = &gate;
            fake_core.description_poisoned = poisoned;
            fake_core.forced_checkpoint_describe_status = if (status == wire.STATUS_OK) null else status;
            const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
            defer {
                runtime.shutdown() catch unreachable;
                runtime.deinit();
            }
            const session = try openSession(runtime);
            const before = fake_core.checkpoint_descriptions;
            const id = try session.prepareRun(.{ .text = "ambiguous admitted failure" });
            var run = try session.beginRun(id);
            var terminal = run.execute();
            run.deinit();
            defer terminal.deinit();
            try std.testing.expectEqual(.abi_status, terminal.failure.?);
            const reusable = status == wire.STATUS_BUSY or (status == wire.STATUS_OK and !poisoned);
            try std.testing.expectEqual(if (reusable) lifecycle.SessionDisposition.reusable else .poisoned, terminal.session_disposition_at_completion);
            try std.testing.expectEqual(before + 1, fake_core.checkpoint_descriptions);
            try session.close(.session_close);
        }
    }
}

test "a Run that continues from history sends no message and takes added messages like any other" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    fake_core.setSessionPlan(.model_error);
    {
        const id = try session.prepareRun(.{ .text = "the turn the model service failed" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?lifecycle.StopReason, .api_error), terminal.stop_reason);
        try std.testing.expect(!terminal.refused_before_admission);
    }
    const before = try session.conversationBounds();
    fake_core.input_enabled = true;
    fake_core.setSessionPlan(.controlled);
    const id = try session.prepareRun(.continue_history);
    var work = ImageRunWork{ .session = session, .id = id };
    {
        const worker = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
        defer worker.join();
        defer fake_core.releaseControlled();
        fake_core.waitRunEntered();
        const handle = lifecycle.RunControl{ .block = session.control_block, .run_id = id, .generation = session.active_run_generation };
        var lease = handle.tryAcquireLease().?;
        defer lease.deinit();
        // The fake announces run entry before the starting callback is delivered.
        while (!lease.inputObservation().ready) std.Thread.yield() catch {};
        try std.testing.expectEqual(lifecycle.InputSubmission{ .accepted = 1 }, lease.submitInput(1, "also this"));
    }
    var terminal = work.result.?;
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, null), terminal.failure);
    try std.testing.expectEqual(@as(?lifecycle.StopReason, .end_turn), terminal.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), fake_core.continue_history_runs);
    // One reply and no user message of its own.
    try std.testing.expectEqual(before.message_count + 1, (try session.conversationBounds()).message_count);
    try session.close(.session_close);
}

test "only a continue Core refused before admission leaves its Session usable after INVALID_STATE" {
    const Case = struct {
        input: lifecycle.RunInput = .continue_history,
        status: u32 = wire.STATUS_INVALID_STATE,
        /// What the Session says of itself afterwards.
        poisoned: bool = false,
        describe_status: ?u32 = null,
        refused: bool,
        usable: bool,
    };
    for ([_]Case{
        .{ .refused = true, .usable = true },
        .{ .status = wire.STATUS_BUSY, .refused = true, .usable = true },
        .{ .status = wire.STATUS_STALE_RUN, .refused = true, .usable = true },
        // A poisoned Session answers INVALID_STATE as well.
        .{ .poisoned = true, .refused = false, .usable = false },
        // What the Session is cannot be read: it is taken as poisoned.
        .{ .describe_status = wire.STATUS_CORE_ERROR, .refused = false, .usable = false },
        .{ .describe_status = wire.STATUS_BUSY, .refused = false, .usable = false },
        // Any other input keeps the rule it had.
        .{ .input = .{ .text = "an ordinary message" }, .refused = false, .usable = false },
    }) |case| {
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        {
            const id = try session.prepareRun(.{ .text = "an earlier turn" });
            var run = try session.beginRun(id);
            var terminal = run.execute();
            run.deinit();
            terminal.deinit();
        }
        const before = try session.conversationBounds();
        fake_core.refuse_next_run_before_admission = case.status;
        fake_core.description_poisoned = case.poisoned;
        fake_core.forced_checkpoint_describe_status = case.describe_status;
        const id = try session.prepareRun(case.input);
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, .abi_status), terminal.failure);
        try std.testing.expectEqual(case.refused, terminal.refused_before_admission);
        try std.testing.expectEqual(if (case.usable) lifecycle.SessionDisposition.reusable else .poisoned, terminal.session_disposition_at_completion);
        if (case.usable) {
            try std.testing.expectEqual(before.message_count, (try session.conversationBounds()).message_count);
            const next_id = try session.prepareRun(.{ .text = "an ordinary message after it" });
            var next = try session.beginRun(next_id);
            var next_terminal = next.execute();
            next.deinit();
            defer next_terminal.deinit();
            try std.testing.expectEqual(@as(?lifecycle.StopReason, .end_turn), next_terminal.stop_reason);
        } else try std.testing.expectError(error.SessionPoisoned, session.prepareRun(.{ .text = "refused" }));
        try session.close(.session_close);
    }
}

test "a goal is given to Core for its Run and taken back after it, and one Core does not take asks for none" {
    for ([_]struct { status: u32, usable: bool }{
        .{ .status = wire.STATUS_OK, .usable = true },
        .{ .status = wire.STATUS_RESOURCE_LIMIT, .usable = true },
        .{ .status = wire.STATUS_BUSY, .usable = true },
        .{ .status = wire.STATUS_INVALID_STATE, .usable = false },
    }) |case| {
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        fake_core.goal_status = case.status;
        const id = try session.prepareRun(.{ .goal = "Sum up every file" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        const taken = case.status == wire.STATUS_OK;
        try std.testing.expectEqual(@intFromBool(taken), fake_core.goal_runs);
        try std.testing.expectEqualStrings(if (taken) "Sum up every file" else "", fake_core.goal);
        try std.testing.expectEqual(if (taken) @as(?usize, 1) else null, fake_core.goal_cleared_after);
        try std.testing.expectEqual(if (taken) null else @as(?lifecycle.TerminalFailure, .abi_status), terminal.failure);
        // Nothing of it is in the Conversation, so nothing is there to take up.
        try std.testing.expectEqual(!taken and case.usable, terminal.refused_before_admission);
        try std.testing.expectEqual(if (case.usable) lifecycle.SessionDisposition.reusable else .poisoned, terminal.session_disposition_at_completion);
        try session.close(.session_close);
    }
}

test "Stop and close deliver once at admission after stale or preflight refusal" {
    const Work = struct {
        session: *lifecycle.Session,
        id: u64,
        result: ?lifecycle.TerminalResult = null,
        fn execute(self: *@This()) void {
            var run = self.session.beginRun(self.id) catch unreachable;
            self.result = run.execute();
            run.deinit();
        }
        fn close(session: *lifecycle.Session) void {
            session.close(.session_close) catch unreachable;
        }
    };
    for ([_]u32{ wire.STATUS_STALE_RUN, wire.STATUS_INVALID_STATE }) |status| {
        for ([_]bool{ false, true }) |closing| {
            fake_core.reset();
            fake_core.setNextPlan(.controlled);
            var gate = fixture.CallbackSignal{};
            gate.arm();
            fake_core.admission_gate = &gate;
            fake_core.forced_abort_status = status;
            const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
            defer {
                runtime.shutdown() catch unreachable;
                runtime.deinit();
            }
            const session = try openSession(runtime);
            const id = try session.prepareRun(.{ .text = "Stop before Core admission" });
            var work = Work{ .session = session, .id = id };
            {
                const thread = try std.Thread.spawn(.{}, Work.execute, .{&work});
                defer thread.join();
                defer gate.markFinished();
                gate.waitUntilEntered();
                if (closing) {
                    const close_thread = try std.Thread.spawn(.{}, Work.close, .{session});
                    defer close_thread.join();
                    defer gate.markFinished();
                    try session.waitForState(.closing);
                } else {
                    try session.requestTermination(id, .{ .interrupted = .user_cancel });
                }
            }
            var terminal = work.result.?;
            defer terminal.deinit();
            try std.testing.expect(terminal.failure == null);
            try std.testing.expectEqual(.aborted, terminal.stop_reason.?);
            try std.testing.expectEqual(.ok, terminal.abort_status.?);
            try std.testing.expectEqual(.aborted, terminal.terminationEffect());
            try std.testing.expect(terminal.first_host_failure == null);
            try std.testing.expectEqual(closing, terminal.event_delivery_lost);
            fake_core.lock();
            const calls = fake_core.abort_calls;
            fake_core.unlock();
            try std.testing.expectEqual(@as(usize, 2), calls);
            try session.close(.session_close);
        }
    }
}

test "starting defers its single abort retry until the first abort returns" {
    const Stop = struct {
        fn request(session: *lifecycle.Session, id: u64) void {
            session.requestTermination(id, .{ .interrupted = .user_cancel }) catch unreachable;
        }
    };
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    var admission = fixture.CallbackSignal{};
    var abort_gate = fixture.CallbackSignal{};
    admission.arm();
    abort_gate.arm();
    fake_core.admission_gate = &admission;
    fake_core.abort_gate = &abort_gate;
    fake_core.forced_abort_status = wire.STATUS_INVALID_STATE;
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "serialized admission cancellation" });
    var work = ImageRunWork{ .session = session, .id = id };
    {
        const worker = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
        defer worker.join();
        defer admission.markFinished();
        admission.waitUntilEntered();
        const stopper = try std.Thread.spawn(.{}, Stop.request, .{ session, id });
        defer stopper.join();
        defer abort_gate.markFinished();
        abort_gate.waitUntilEntered();
        admission.markFinished();
        var pending = false;
        for (0..5000) |_| {
            session.mutex.lockUncancelable(std.testing.io);
            pending = session.abort_retry_pending;
            session.mutex.unlock(std.testing.io);
            if (pending) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(pending);
        fake_core.lock();
        const calls = fake_core.abort_calls;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 1), calls);
    }
    var terminal = work.result.?;
    defer terminal.deinit();
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(.ok, terminal.abort_status.?);
    try std.testing.expectEqual(.aborted, terminal.stop_reason.?);
    try std.testing.expectEqual(@as(usize, 2), fake_core.abort_calls);
    try session.close(.session_close);
}

test "closing validates UI payloads and retains real faults without undoing close" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    fake_core.forced_abort_status = wire.STATUS_TOO_LATE;
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "validate even during close" });
    var work = ImageRunWork{ .session = session, .id = id };
    {
        const worker = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
        defer worker.join();
        defer fake_core.releaseControlled();
        fake_core.waitRunEntered();
        const closer = try std.Thread.spawn(.{}, fixture.closeOnThread, .{session});
        defer closer.join();
        defer fake_core.releaseControlled();
        try session.waitForState(.closing);
        const identity = imageIdentity(session, id);
        var response: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
        try std.testing.expectEqual(wire.UI_FATAL, lifecycle.Session.onUiRequest(session, &identity, sdk.bytesView("{}"), &response));
    }
    var terminal = work.result.?;
    defer terminal.deinit();
    try std.testing.expectEqual(lifecycle.HostFailure{ .callback_failure = .ui }, terminal.first_host_failure.?);
    try std.testing.expect(terminal.controlled_callback_close == null);
    try std.testing.expectEqual(.closing, terminal.session_disposition_at_completion);
    try std.testing.expectEqual(.closed, session.snapshot().state);
}

test "Host tool fatal replies retain failure facts and reject a successful Core return" {
    for ([_]wire.HostExecuteFnV1{ lifecycle.Session.executeImage, lifecycle.Session.executePresentation, lifecycle.Session.executeMcpManage }) |execute| {
        for ([_]bool{ false, true }) |core_ok| {
            fake_core.reset();
            fake_core.setNextPlan(if (core_ok) .controlled else .controlled_callback_failed);
            const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
            defer {
                runtime.shutdown() catch unreachable;
                runtime.deinit();
            }
            const session = try openSession(runtime);
            const id = try session.prepareRun(.{ .text = "fatal Host callback" });
            var work = ImageRunWork{ .session = session, .id = id };
            {
                const worker = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
                defer worker.join();
                defer fake_core.releaseControlled();
                fake_core.waitRunEntered();
                const identity = imageIdentity(session, id);
                try std.testing.expectEqual(wire.HOST_FATAL, execute(runtime, &identity, sdk.bytesView("{}"), null));
            }
            var terminal = work.result.?;
            defer terminal.deinit();
            try std.testing.expectEqual(lifecycle.HostFailure{ .callback_failure = .event }, terminal.first_host_failure.?);
            try std.testing.expectEqual(if (core_ok) lifecycle.TerminalFailure.dependency_contract else .abi_status, terminal.failure.?);
            const decision = fixture.product_task.testing.policy_module.classifyAgentTerminal(&terminal);
            try std.testing.expectEqual(if (core_ok) fixture.product_task.testing.state_module.RunCause.dependency_contract_failure else .event_pipeline_failure, decision.cause.?);
            try session.close(.session_close);
        }
    }
}

test "closing Host tool fatal is controlled while unexplained callback failure has a cause" {
    for ([_]wire.HostExecuteFnV1{ lifecycle.Session.executeImage, lifecycle.Session.executePresentation, lifecycle.Session.executeMcpManage }) |execute| {
        fake_core.reset();
        fake_core.setNextPlan(.controlled_callback_failed);
        fake_core.forced_abort_status = wire.STATUS_TOO_LATE;
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "Host callback meets close" });
        var work = ImageRunWork{ .session = session, .id = id };
        {
            const worker = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
            defer worker.join();
            defer fake_core.releaseControlled();
            fake_core.waitRunEntered();
            const closer = try std.Thread.spawn(.{}, fixture.closeOnThread, .{session});
            defer closer.join();
            defer fake_core.releaseControlled();
            try session.waitForState(.closing);
            const identity = imageIdentity(session, id);
            var result: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
            try std.testing.expectEqual(wire.HOST_FATAL, execute(runtime, &identity, sdk.bytesView("{}"), &result));
        }
        var terminal = work.result.?;
        defer terminal.deinit();
        try std.testing.expect(terminal.first_host_failure == null);
        try std.testing.expectEqual(.controlled_close, terminal.terminationEffect());
        const decision = fixture.product_task.testing.policy_module.classifyAgentTerminal(&terminal);
        try std.testing.expectEqual(.session_close, decision.cause.?);
    }
    fake_core.reset();
    fake_core.setNextPlan(.callback_failed);
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "Core callback failure without a captured boundary" });
    var run = try session.beginRun(id);
    var terminal = run.execute();
    run.deinit();
    defer terminal.deinit();
    const decision = fixture.product_task.testing.policy_module.classifyAgentTerminal(&terminal);
    try std.testing.expectEqual(.event_pipeline_failure, decision.cause.?);
    try session.close(.session_close);
}

test "Host failure remains independent when Stop occupied the control slot first" {
    const Work = struct {
        session: *lifecycle.Session,
        id: u64,
        result: ?lifecycle.TerminalResult = null,
        fn execute(self: *@This()) void {
            var run = self.session.beginRun(self.id) catch unreachable;
            self.result = run.execute();
            run.deinit();
        }
    };
    fake_core.reset();
    fake_core.setNextPlan(.controlled_callback_failed);
    var gate = fixture.CallbackSignal{};
    gate.arm();
    fake_core.admission_gate = &gate;
    fake_core.forced_abort_status = wire.STATUS_INVALID_STATE;
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "Host failure after Stop" });
    var work = Work{ .session = session, .id = id };
    {
        const thread = try std.Thread.spawn(.{}, Work.execute, .{&work});
        defer thread.join();
        defer gate.markFinished();
        gate.waitUntilEntered();
        try session.requestTermination(id, .{ .interrupted = .user_cancel });
        try session.requestTermination(id, .{ .event_pump_failure = .allocation });
    }
    var terminal = work.result.?;
    defer terminal.deinit();
    try std.testing.expectEqual(.callback_failed, terminal.abi_status.?);
    try std.testing.expectEqual(lifecycle.TerminationSignal{ .interrupted = .user_cancel }, terminal.termination_signal.?);
    try std.testing.expectEqual(lifecycle.HostFailure{ .event_pump_failure = .allocation }, terminal.first_host_failure.?);
    try session.close(.session_close);
}

fn expectModelError(terminal: *const lifecycle.TerminalResult, run_id: u64) !void {
    const detail = &(terminal.model_error orelse return error.ExpectedModelError);
    const value = detail.view();
    try std.testing.expectEqual(run_id, value.run_id);
    try std.testing.expectEqual(.authentication, value.category);
    try std.testing.expectEqualStrings("fixture_auth_code", value.code.?);
    try std.testing.expectEqualStrings("authentication_error", value.type.?);
    try std.testing.expectEqualStrings("fixture provider rejected credential", value.message);
    try std.testing.expectEqualStrings("fixture_request", value.request_id.?);
    try std.testing.expectEqual(@as(?u16, 401), value.http_status);
    try std.testing.expectEqual(.not_retryable, value.retry);
    try std.testing.expectEqual(@as(u32, 1), value.attempts);
    try std.testing.expect(!value.truncated);
}

fn drainWithoutModelError(runtime: *lifecycle.Runtime) !void {
    while (runtime.takeEvent()) |event| {
        var owned = event;
        defer owned.deinit();
        if (owned.event.value == .known)
            try std.testing.expect(owned.event.value.known != .model_error);
    }
}

test "model error is owned and delivered for Text multimodal and Skill Runs" {
    for (0..3) |kind| {
        fake_core.reset();
        fake_core.setNextPlan(.model_error);
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(root);
        var catalog = try runtime.querySkillCatalog(.{ .canonical_user_home = root, .target = .{ .workspace = .{ .canonical_root = root, .epoch = "model-error-workspace" } } });
        defer catalog.projection.deinit();
        const session = try runtime.createSession(.{
            .task_id = test_task_id,
            .binding_epoch = test_binding_epoch,
            .model_binding = fixtureModelBinding(.anthropic_messages),
            .permission_mode = .default,
            .shell_policy = .disabled,
            .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
            .canonical_user_home = root,
            .workspace_epoch = "model-error-workspace",
            .skill_catalog = catalog.lease,
            .skill_policy = .{ .granted_skill_ids = &.{fixture.fixture_skill_id} },
        });
        try runtime.releaseSkillCatalog(catalog.lease);
        const input: lifecycle.RunInput = switch (kind) {
            0 => .{ .text = "model error" },
            1 => .{ .multimodal = .{ .parts = &.{ .{ .text = "model error" }, .{ .image = .{ .format = .png, .bytes = &.{1} } } } } },
            else => .{ .skill = .{ .skill_id = fixture.fixture_skill_id, .catalog_revision = fixture.fixture_catalog_revision, .argument_values = &.{ "src/main.zig", "correctness" } } },
        };
        const id = try session.prepareRun(input);
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expect(terminal.failure == null);
        try std.testing.expectEqual(.api_error, terminal.stop_reason.?);
        try std.testing.expectEqual(.reusable, terminal.session_disposition_at_completion);
        try expectModelError(&terminal, id);
        try drainWithoutModelError(runtime);
        try session.close(.session_close);
        try runtime.releaseClosedSession(session);
        // No view or SDK parse owner points back into the released Session.
        try expectModelError(&terminal, id);
    }
}

test "model error violations close admission and suppress public details" {
    const cases = [_]struct { plan: Plan, reason: ?lifecycle.CallbackRejection.Reason }{
        .{ .plan = .model_error_missing, .reason = .missing_model_error },
        .{ .plan = .model_error_duplicate, .reason = .duplicate_model_error },
        .{ .plan = .model_error_wrong_id, .reason = .identity_mismatch },
        .{ .plan = .model_error_after_terminal, .reason = .model_error_after_terminal },
        .{ .plan = .model_error_wrong_stop, .reason = .unexpected_model_error },
        .{ .plan = .model_error_oversized, .reason = .invalid_model_error },
        .{ .plan = .model_error_identity_failed, .reason = .identity_mismatch },
        .{ .plan = .model_error_counts_failed, .reason = null },
    };
    for (cases) |case| {
        fake_core.reset();
        fake_core.setNextPlan(case.plan);
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "reject model error violation" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expectEqual(.dependency_contract, terminal.failure.?);
        try std.testing.expect(terminal.model_error == null);
        try std.testing.expect(terminal.input_counts == null);
        try std.testing.expectEqual(.poisoned, terminal.session_disposition_at_completion);
        try std.testing.expectEqual(.poisoned, session.snapshot().state);
        try std.testing.expectError(error.SessionPoisoned, session.prepareRun(.{ .text = "cannot continue" }));
        if (case.reason) |reason| try std.testing.expectEqual(reason, terminal.first_callback_rejection.?.reason);
        try drainWithoutModelError(runtime);
        try session.close(.session_close);
    }
}

test "model error survives event rejection and ABI failures without reading non-OK StopReason" {
    for ([_]Plan{ .model_error_callback_failed, .model_error_core_error }) |plan| {
        fake_core.reset();
        fake_core.setNextPlan(plan);
        const runtime = try fixture.createTestRuntime(.{
            .max_sessions = 1,
            .max_event_bytes = 4096,
            .event_capacity = 2,
            .per_session_event_capacity = 2,
            .control_reserved_capacity = 0,
            .per_session_control_reserved_capacity = 0,
        });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "keep supplemental observation" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        try std.testing.expectEqual(.abi_status, terminal.failure.?);
        try std.testing.expect(terminal.stop_reason == null);
        try std.testing.expect(terminal.raw_stop_reason_code == null);
        try expectModelError(&terminal, id);
        if (plan == .model_error_callback_failed) {
            try std.testing.expectEqual(.callback_failed, terminal.abi_status.?);
            try std.testing.expectEqual(lifecycle.TerminationSignal{ .event_pump_failure = .event_too_large }, terminal.termination_signal.?);
        } else try std.testing.expectEqual(.core_error, terminal.abi_status.?);
        try drainWithoutModelError(runtime);
        try session.close(.session_close);
    }
}

test "model error is suppressed when Core returns with an active callback" {
    fake_core.reset();
    var signal = fixture.CallbackSignal{};
    fake_core.setCallbackSignal(&signal);
    defer fake_core.setCallbackSignal(null);
    fake_core.setNextPlan(.model_error_callback_outlives_run);
    const runtime = try fixture.createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1, .event_ready_notifier = .{ .context = &signal, .notify_fn = fixture.CallbackSignal.notify } });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        fixture.deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const id = try fixture.submitSession(session, "quiescence violation after model error");
    try session.waitRun(id);
    signal.waitUntilFinished();
    var terminal = takeTestTerminal(session, id);
    defer terminal.deinit();
    try std.testing.expectEqual(.dependency_contract, terminal.failure.?);
    try std.testing.expect(terminal.model_error == null);
    try std.testing.expectEqual(.callbacks_in_flight, terminal.first_callback_rejection.?.reason);
    try std.testing.expectEqual(.poisoned, terminal.session_disposition_at_completion);
    try drainWithoutModelError(runtime);
    try session.close(.session_close);
}

test "model error remains a fact when a later cancellation is too late" {
    const Work = struct {
        session: *lifecycle.Session,
        id: u64,
        result: ?lifecycle.TerminalResult = null,
        fn execute(self: *@This()) void {
            var run = self.session.beginRun(self.id) catch unreachable;
            self.result = run.execute();
            run.deinit();
        }
    };
    fake_core.reset();
    fake_core.setNextPlan(.model_error_controlled);
    fake_core.forced_abort_status = wire.STATUS_TOO_LATE;
    var signal = fixture.CallbackSignal{};
    signal.arm();
    fake_core.setCallbackSignal(&signal);
    defer fake_core.setCallbackSignal(null);
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "model error precedes cancellation" });
    var work = Work{ .session = session, .id = id };
    {
        const thread = try std.Thread.spawn(.{}, Work.execute, .{&work});
        defer thread.join();
        defer fake_core.releaseControlled();
        signal.waitUntilEntered();
        try session.requestTermination(id, .{ .interrupted = .user_cancel });
        fake_core.releaseControlled();
    }
    var terminal = work.result.?;
    defer terminal.deinit();
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(.api_error, terminal.stop_reason.?);
    try std.testing.expectEqual(.too_late, terminal.abort_status.?);
    try std.testing.expectEqual(lifecycle.TerminationSignal{ .interrupted = .user_cancel }, terminal.termination_signal.?);
    try expectModelError(&terminal, id);
    try drainWithoutModelError(runtime);
    try session.close(.session_close);
}

test "model error survives close after capture until the Run and callbacks quiesce" {
    const Work = struct {
        session: *lifecycle.Session,
        id: u64,
        result: ?lifecycle.TerminalResult = null,
        fn execute(self: *@This()) void {
            var run = self.session.beginRun(self.id) catch unreachable;
            self.result = run.execute();
            run.deinit();
        }
    };
    fake_core.reset();
    fake_core.setNextPlan(.model_error_controlled);
    fake_core.forced_abort_status = wire.STATUS_TOO_LATE;
    var signal = fixture.CallbackSignal{};
    signal.arm();
    fake_core.setCallbackSignal(&signal);
    defer fake_core.setCallbackSignal(null);
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "close after model error capture" });
    var work = Work{ .session = session, .id = id };
    {
        const worker = try std.Thread.spawn(.{}, Work.execute, .{&work});
        defer worker.join();
        defer fake_core.releaseControlled();
        signal.waitUntilEntered();
        const closing = try std.Thread.spawn(.{}, fixture.closeOnThread, .{session});
        defer closing.join();
        defer fake_core.releaseControlled();
        try session.waitForState(.closing);
        fake_core.releaseControlled();
    }
    var terminal = work.result.?;
    defer terminal.deinit();
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(.ok, terminal.abi_status.?);
    try std.testing.expectEqual(.api_error, terminal.stop_reason.?);
    try std.testing.expect(terminal.event_delivery_lost);
    try std.testing.expect(terminal.first_callback_rejection == null);
    try std.testing.expect(terminal.session_disposition_at_completion != .reusable);
    try std.testing.expectEqual(.closed, session.snapshot().state);
    try runtime.releaseClosedSession(session);
    try expectModelError(&terminal, id);
    try drainWithoutModelError(runtime);
}

test "model error results survive the next Run and Runtime destruction" {
    fake_core.reset();
    fake_core.setNextPlan(.model_error);
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    var runtime_live = true;
    defer if (runtime_live) {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    };
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "first failure" });
    var run = try session.beginRun(id);
    var first = run.execute();
    run.deinit();
    defer first.deinit();
    try drainWithoutModelError(runtime);
    const raw: *fixture.FakeSession = @ptrCast(@alignCast(session.raw.?));
    raw.lock();
    raw.plan = .immediate;
    raw.unlock();
    const second_id = try session.prepareRun(.{ .text = "later explicit Run" });
    var second_run = try session.beginRun(second_id);
    var second = second_run.execute();
    second_run.deinit();
    defer second.deinit();
    try std.testing.expect(second.model_error == null);
    try std.testing.expectEqual(.end_turn, second.stop_reason.?);
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    try runtime.shutdown();
    runtime.deinit();
    runtime_live = false;
    try expectModelError(&first, id);
}

test "model error state is empty after prepared cancellation and before-Core interruption" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const cancelled = try session.prepareRun(.{ .text = "cancel reservation" });
    try session.cancelPreparedRun(cancelled);
    const id = try session.prepareRun(.{ .text = "interrupt before Core" });
    var run = try session.beginRun(id);
    try session.requestTermination(id, .{ .interrupted = .user_cancel });
    var terminal = run.execute();
    run.deinit();
    defer terminal.deinit();
    try std.testing.expect(terminal.model_error == null);
    try std.testing.expect(terminal.abi_status == null);
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(@as(usize, 0), fake_core.run_calls);
    try session.close(.session_close);
}

test "checkpoint waits for a credential update and close can cancel that wait" {
    const Work = struct {
        session: *lifecycle.Session,
        finished: std.atomic.Value(bool) = .init(false),
        outcome: ?lifecycle.CheckpointOutcome = null,
        failure: ?anyerror = null,

        fn update(self: *@This()) void {
            self.session.updateCredential("held-checkpoint-update") catch unreachable;
        }

        fn exportCheckpoint(self: *@This()) void {
            defer self.finished.store(true, .release);
            var collector = CheckpointCollector{};
            self.outcome = self.session.exportCheckpoint(checkpoint_test_limits, collector.sink(), 0, 0, "fixture-model") catch |err| {
                self.failure = err;
                return;
            };
        }

        fn releaseUpdate() void {
            fake_core.lock();
            fake_core.allow_credential_update = true;
            fake_core.credential_update_condition.broadcast(std.testing.io);
            fake_core.unlock();
        }
    };
    for ([_]bool{ false, true }) |close_while_waiting| {
        fake_core.reset();
        fake_core.hold_credential_update = true;
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        defer closeSession(session, .session_close) catch unreachable;
        var work: Work = .{ .session = session };
        {
            const updating = try std.Thread.spawn(.{}, Work.update, .{&work});
            defer updating.join();
            defer Work.releaseUpdate();
            fake_core.lock();
            while (!fake_core.credential_update_entered) fake_core.credential_update_condition.waitUncancelable(std.testing.io, &fake_core.mutex);
            fake_core.unlock();
            const exporting = try std.Thread.spawn(.{}, Work.exportCheckpoint, .{&work});
            defer exporting.join();
            var closing: ?std.Thread = null;
            defer if (closing) |thread| thread.join();
            defer Work.releaseUpdate();
            for (0..5000) |_| {
                session.lock();
                const references = session.active_refs;
                session.unlock();
                if (references == 2 or work.finished.load(.acquire)) break;
                try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
            } else return error.CheckpointDidNotWait;
            try std.testing.expect(!work.finished.load(.acquire));
            if (close_while_waiting) {
                closing = try std.Thread.spawn(.{}, closeOnThread, .{session});
                try session.waitForState(.closing);
            }
            Work.releaseUpdate();
        }
        if (close_while_waiting) {
            try std.testing.expectEqual(error.SessionClosing, work.failure.?);
            try std.testing.expect(work.outcome == null);
        } else {
            try std.testing.expect(work.failure == null);
            var outcome = work.outcome.?;
            defer outcome.deinit();
            try std.testing.expect(outcome == .success);
        }
    }
}

test "credential update keeps Session identity and rejects invalid input before Core" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const raw: *fixture.FakeSession = @ptrCast(@alignCast(session.raw.?));
    try session.updateCredential("updated-fixture-credential");
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("updated-fixture-credential", &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, &raw.credential_digest);
    const oversized = [_]u8{'x'} ** 4097;
    for ([_][]const u8{ "", "contains space", "bad\r\nheader", &.{0xff}, &oversized }) |value|
        try std.testing.expectError(error.InvalidCredential, session.updateCredential(value));
    try std.testing.expectEqual(@as(usize, 1), fake_core.credential_updates);
    try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "credential update refusals keep the previous credential and busy violates the contract" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const raw: *fixture.FakeSession = @ptrCast(@alignCast(session.raw.?));
    const original = raw.credential_digest;
    for ([_]u32{ wire.STATUS_INVALID_ARGUMENT, wire.STATUS_OUT_OF_MEMORY, wire.STATUS_RESOURCE_LIMIT }) |status| {
        fake_core.forced_update_credential_status = status;
        if (status == wire.STATUS_RESOURCE_LIMIT)
            try std.testing.expectError(error.CredentialUpdateResourceLimit, session.updateCredential("new-fixture"))
        else
            try std.testing.expectError(error.CredentialUpdateFailed, session.updateCredential("new-fixture"));
        try std.testing.expectEqualSlices(u8, &original, &raw.credential_digest);
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    }
    fake_core.forced_update_credential_status = wire.STATUS_BUSY;
    try std.testing.expectError(error.CredentialUpdateContract, session.updateCredential("new-fixture"));
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "credential update is available during a Run waiting for permission" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "wait across credential rotation");
    try session.waitForState(.waiting_ui);
    try session.updateCredential("rotated-while-waiting");
    try std.testing.expectEqual(lifecycle.SessionState.waiting_ui, session.snapshot().state);
    try cancelSession(session, run_id, .user_cancel);
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, null), terminal.failure);
    try closeSession(session, .session_close);
}

test "credential update retains the raw Session while close waits" {
    const Work = struct {
        session: *lifecycle.Session,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.session.updateCredential("held-update-fixture") catch |err| {
                self.failure = err;
            };
        }
    };
    fake_core.reset();
    fake_core.hold_credential_update = true;
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    var work: Work = .{ .session = session };
    const updating = try std.Thread.spawn(.{}, Work.run, .{&work});
    fake_core.lock();
    while (!fake_core.credential_update_entered) fake_core.credential_update_condition.waitUncancelable(std.testing.io, &fake_core.mutex);
    fake_core.unlock();
    const closing = try std.Thread.spawn(.{}, closeOnThread, .{session});
    try session.waitForState(.closing);
    fake_core.lock();
    const destroyed_early = fake_core.session_destroyed;
    fake_core.allow_credential_update = true;
    fake_core.credential_update_condition.broadcast(std.testing.io);
    fake_core.unlock();
    updating.join();
    closing.join();
    try std.testing.expectEqual(@as(usize, 0), destroyed_early);
    try std.testing.expect(work.failure == null);
}

test "credential update contract failure stops the active Run and poisons its Session" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "refuse unexpected busy");
    try session.waitForState(.waiting_ui);
    fake_core.forced_update_credential_status = wire.STATUS_BUSY;
    try std.testing.expectError(error.CredentialUpdateContract, session.updateCredential("fixture-replacement"));
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, .dependency_contract), terminal.failure);
    try std.testing.expectEqual(lifecycle.SessionDisposition.poisoned, terminal.session_disposition_at_completion);
    try std.testing.expectEqual(lifecycle.TerminationSignal{ .credential_update_failure = .dependency_contract }, terminal.termination_signal.?);
    try closeSession(session, .session_close);
}

test "credential update contract failure before execution never enters Core" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try session.prepareRun(.{ .text = "fail before Core" });
    fake_core.forced_update_credential_status = 0xffffffff;
    try std.testing.expectError(error.CredentialUpdateContract, session.updateCredential("fixture-replacement"));
    var run = try session.beginRun(run_id);
    var terminal = run.execute();
    defer terminal.deinit();
    run.deinit();
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, .dependency_contract), terminal.failure);
    try std.testing.expectEqual(lifecycle.SessionDisposition.poisoned, terminal.session_disposition_at_completion);
    try closeSession(session, .session_close);
}

test "a shared Session is asked about at any time, declines at any time, and lets go while idle" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 2 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id: lifecycle.handoff.RequestId = "0123456789abcdef".*;
    fake_core.handoff_poll = "{\"request\":{\"request_id\":\"0123456789abcdef\",\"requester_product\":\"metacodes\",\"requested_at_ms\":1}}";
    const polled = try runtime.pollHandoffs(&.{ session.id, session.id + 100 }, std.testing.allocator);
    defer std.testing.allocator.free(polled);
    try std.testing.expectEqual(id, polled[0].poll.request.id);
    try std.testing.expectEqualDeep(lifecycle.handoff.Poll{ .failed = .other }, polled[1].poll);
    try std.testing.expectEqual(@as(usize, 1), fake_core.handoff_calls);

    // A Run that waits for its turn is MetaWork's own affair: AgentCore is at
    // rest and takes requests, so they are seen and declined all the same.
    const run_id = try session.prepareRun(.{ .text = "busy" });
    try std.testing.expectEqual(id, session.pollHandoff().request.id);
    try std.testing.expectEqual(lifecycle.handoff.Result.done, try session.answerHandoff(.{ .decline = .{ .id = id, .reason = .host_queue } }));
    try std.testing.expectEqualStrings("{\"action\":\"decline\",\"request_id\":\"0123456789abcdef\",\"reason\":\"host_queue\"}", fake_core.last_handoff[0..fake_core.last_handoff_len]);
    try std.testing.expectEqual(lifecycle.SessionState.queued, session.snapshot().state);
    // Letting go is not for a Session with work.
    try std.testing.expectError(error.SessionNotIdle, session.answerHandoff(.{ .prepare_yield = id }));
    try std.testing.expectEqual(@as(usize, 3), fake_core.handoff_calls);
    try session.cancelPreparedRun(run_id);

    fake_core.handoff_yield = "{\"ready\":false,\"reason\":\"share_copy_unsaved\"}";
    try std.testing.expectEqualDeep(lifecycle.handoff.Result{ .not_ready = .share_copy_unsaved }, try session.answerHandoff(.{ .prepare_yield = id }));
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    fake_core.handoff_yield = "{\"ready\":true,\"wakeups\":1,\"content_id\":\"9:ab:cd\"}";
    const ready = try session.answerHandoff(.{ .prepare_yield = id });
    try std.testing.expectEqualStrings("9:ab:cd", ready.ready.content_id.slice());
    try std.testing.expectEqual(lifecycle.handoff.Result.done, try session.answerHandoff(.abort_yield));
    try std.testing.expectEqualStrings("{\"action\":\"abort_yield\",\"reason\":\"host_busy\"}", fake_core.last_handoff[0..fake_core.last_handoff_len]);
    try closeSession(session, .session_close);
    try std.testing.expectError(error.SessionClosing, session.answerHandoff(.abort_yield));
    try std.testing.expectError(error.SessionClosing, session.answerHandoff(.{ .decline = .{ .id = id, .reason = .host_busy } }));
    try std.testing.expectEqualDeep(lifecycle.handoff.Poll.none, session.pollHandoff());
}

const HandoffCall = struct {
    session: *lifecycle.Session,
    what: union(enum) { answer: lifecycle.handoff.Answer, poll, close },
    result: lifecycle.Error!lifecycle.handoff.Result = .done,
    polled: lifecycle.handoff.Poll = .none,

    fn run(self: *HandoffCall) void {
        switch (self.what) {
            .answer => |answer| self.result = self.session.answerHandoff(answer),
            // As the Runtime asks: with a reference of its own.
            .poll => if (self.session.retainReference()) {
                defer self.session.releaseReference();
                self.polled = self.session.pollHandoff();
            },
            .close => self.session.close(.session_close) catch |err| {
                self.result = err;
            },
        }
    }
};

test "a Session closes only after a call about who waits for it, and takes none from then on" {
    const id: lifecycle.handoff.RequestId = "0123456789abcdef".*;
    for ([_]@FieldType(HandoffCall, "what"){ .{ .answer = .{ .decline = .{ .id = id, .reason = .host_busy } } }, .poll }) |what| {
        fake_core.reset();
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const raw: *fixture.FakeSession = @ptrCast(@alignCast(session.raw.?));
        fake_core.handoff_poll = "{\"request\":null}";
        fake_core.holdNextHandoff();
        var call: HandoffCall = .{ .session = session, .what = what };
        const calling = try std.Thread.spawn(.{}, HandoffCall.run, .{&call});
        fake_core.waitHandoffEntered();
        var close: HandoffCall = .{ .session = session, .what = .close };
        const closing = try std.Thread.spawn(.{}, HandoffCall.run, .{&close});
        while (session.snapshot().state != .closing) try std.Thread.yield();
        // Neither asks once it closes, and Core still has the Session.
        const calls = fake_core.handoffCalls();
        try std.testing.expectError(error.SessionClosing, session.answerHandoff(.{ .decline = .{ .id = id, .reason = .host_busy } }));
        try std.testing.expectEqualDeep(lifecycle.handoff.Poll.none, session.pollHandoff());
        try std.testing.expectEqual(calls, fake_core.handoffCalls());
        try std.testing.expect(!raw.destroyed);
        fake_core.letHandoffOut();
        calling.join();
        closing.join();
        _ = try call.result;
        _ = try close.result;
        try std.testing.expectEqual(lifecycle.SessionState.closed, session.snapshot().state);
        try closeSession(session, .session_close);
    }
}

test "one request is never both granted and declined" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id: lifecycle.handoff.RequestId = "0123456789abcdef".*;
    const decline: lifecycle.handoff.Answer = .{ .decline = .{ .id = id, .reason = .host_busy } };

    // While it is being let go of, and once it is, nothing is declined.
    fake_core.handoff_yield = "{\"ready\":true,\"wakeups\":0,\"content_id\":\"9:ab:cd\"}";
    fake_core.holdNextHandoff();
    var yields: HandoffCall = .{ .session = session, .what = .{ .answer = .{ .prepare_yield = id } } };
    var yielding = try std.Thread.spawn(.{}, HandoffCall.run, .{&yields});
    fake_core.waitHandoffEntered();
    try std.testing.expectError(error.SessionNotIdle, session.answerHandoff(decline));
    fake_core.letHandoffOut();
    yielding.join();
    try std.testing.expect(try yields.result == .ready);
    try std.testing.expectError(error.SessionNotIdle, session.answerHandoff(decline));
    try std.testing.expectEqual(@as(usize, 1), fake_core.handoffCalls());
    // Taken back, or refused, the next request can be declined again.
    try std.testing.expectEqual(lifecycle.handoff.Result.done, try session.answerHandoff(.abort_yield));
    try std.testing.expectEqual(lifecycle.handoff.Result.done, try session.answerHandoff(decline));
    fake_core.handoff_yield = "{\"ready\":false,\"reason\":\"share_copy_unsaved\"}";
    try std.testing.expect(try session.answerHandoff(.{ .prepare_yield = id }) == .not_ready);

    // A decline under way is finished first; then nobody waits any more.
    fake_core.handoff_yield = "{\"ready\":false,\"reason\":\"request_cancelled\"}";
    fake_core.holdNextHandoff();
    var declines: HandoffCall = .{ .session = session, .what = .{ .answer = decline } };
    const declining = try std.Thread.spawn(.{}, HandoffCall.run, .{&declines});
    fake_core.waitHandoffEntered();
    const calls = fake_core.handoffCalls();
    yielding = try std.Thread.spawn(.{}, HandoffCall.run, .{&yields});
    try std.testing.io.sleep(.fromMilliseconds(30), .awake);
    try std.testing.expectEqual(calls, fake_core.handoffCalls());
    fake_core.letHandoffOut();
    declining.join();
    yielding.join();
    try std.testing.expectEqual(lifecycle.handoff.Result.done, try declines.result);
    try std.testing.expectEqualDeep(lifecycle.handoff.Result{ .not_ready = .request_cancelled }, try yields.result);
    try std.testing.expectEqual(calls + 1, fake_core.handoffCalls());
    try closeSession(session, .session_close);
}

test "a call refused because the Session is being let go does not cost the Session" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const refused = wire.STATUS_SESSION_HANDOFF_IN_PROGRESS;
    fake_core.forced_reasoning_effort_status = refused;
    try std.testing.expectError(error.SessionNotIdle, session.setReasoningEffort(.high));
    fake_core.forced_update_credential_status = refused;
    try std.testing.expectError(error.CredentialUpdateFailed, session.updateCredential("fixture-replacement"));
    fake_core.forced_update_credential_status = null;
    fake_core.handoff_poll = "{\"request\":null}";
    fake_core.handoff_status = refused;
    try std.testing.expectEqualDeep(lifecycle.handoff.Poll{ .failed = .handing_over }, session.pollHandoff());
    fake_core.handoff_status = wire.STATUS_OK;
    fake_core.forceNextCompactStatus(refused);
    var compact = try session.executePreparedCompact(try session.prepareCompact());
    defer compact.deinit();
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, .abi_status), compact.failure);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try session.setReasoningEffort(.high);
    const run_id = try session.prepareRun(.{ .text = "goes on" });
    var run = try session.beginRun(run_id);
    var terminal = run.execute();
    // Closing waits until the Run has let go of the Session.
    run.deinit();
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
    try closeSession(session, .session_close);
}

const CatalogSourceTracker = struct {
    references: std.atomic.Value(usize) = .init(1),
    deny: bool = false,

    fn lifetime(self: *@This()) lifecycle.CatalogSourceLifetime {
        return .{ .context = self, .retain_fn = retain, .release_fn = release };
    }

    fn retain(context: *anyopaque) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.deny) return false;
        _ = self.references.fetchAdd(1, .monotonic);
        return true;
    }

    fn release(context: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        std.debug.assert(self.references.fetchSub(1, .acq_rel) > 1);
    }
};

test "GenerateImage fixture initializer uses the same fixed tool as product init" {
    const Http = struct {
        fn perform(_: ?*anyopaque, _: lifecycle.CompletionHttpRequest, _: *const lifecycle.CompletionCancellation, _: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
            return error.Unexpected;
        }
    };
    fake_core.reset();
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{
        .transport = .{ .perform_fn = Http.perform },
    });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    try std.testing.expect(fake_core.image_tool_seen);
    const session = try openSession(runtime);
    try std.testing.expectEqual(@as(usize, 22), fake_core.last_allowed_tool_count);
    try std.testing.expectEqualStrings("GenerateImage", std.mem.sliceTo(&fake_core.last_allowed_tool_names[10], 0));
    const run_id = try session.prepareRun(.{ .text = "ordinary text remains available" });
    var run = try session.beginRun(run_id);
    defer run.deinit();
    var terminal = run.execute();
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, null), terminal.failure);
    try std.testing.expectEqual(@as(usize, 0), runtime.image_budget.used.load(.acquire));
}
const deinitTestComposition = fixture.deinitTestComposition;
const createTestComposition = fixture.createTestComposition;
const createTestRuntime = fixture.createTestRuntime;
const closeOnThread = fixture.closeOnThread;
const cancelOnThread = fixture.cancelOnThread;
const failPipelineOnThread = fixture.failPipelineOnThread;
const CallbackSignal = fixture.CallbackSignal;

const ImageRunWork = struct {
    session: *lifecycle.Session,
    id: u64,
    result: ?lifecycle.TerminalResult = null,
    fn execute(self: *@This()) void {
        var run = self.session.beginRun(self.id) catch @panic("image fake Run failed");
        self.result = run.execute();
        run.deinit();
    }
};

const ImageInvocation = struct {
    tool: wire.HostToolV1,
    identity: wire.RunContextV1,
    result: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 },
    status: u32 = wire.HOST_FATAL,
    fn execute(self: *@This()) void {
        self.status = self.tool.execute.?(self.tool.ctx, &self.identity, sdk.bytesView("{\"prompt\":\"red pixel\"}"), &self.result);
    }
    fn release(self: *@This()) void {
        self.tool.release_result.?(self.tool.ctx, &self.result);
    }
};

fn imageIdentity(session: *lifecycle.Session, id: u64) wire.RunContextV1 {
    const raw: *fixture.FakeSession = @ptrCast(@alignCast(session.raw.?));
    var result = std.mem.zeroes(wire.RunContextV1);
    result.struct_size = @sizeOf(wire.RunContextV1);
    result.session = session.raw;
    result.run_id = id;
    result.session_id = sdk.bytesView(raw.session_id[0..raw.session_id_len]);
    return result;
}

const ImageNoEffects = struct {
    calls: usize = 0,
    fn perform(context: ?*anyopaque, _: lifecycle.CompletionHttpRequest, _: *const lifecycle.CompletionCancellation, _: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        return error.Unexpected;
    }
    fn commit(_: *anyopaque, _: []const u8, _: lifecycle.ImageGenerationFormat, _: *const lifecycle.CompletionCancellation) lifecycle.ImageGenerationOutputResult {
        return .{ .failed = .{ .code = .write_failed } };
    }
};

test "GenerateImage fake Core rejects wrong Run Session identity and callbacks after close" {
    for (0..4) |fault| {
        fake_core.reset();
        fake_core.setNextPlan(.controlled);
        var network: ImageNoEffects = .{};
        const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "identity injection" });
        var work: ImageRunWork = .{ .session = session, .id = id };
        const thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
        fake_core.waitRunEntered();
        var invocation: ImageInvocation = .{ .tool = fake_core.image_tool.?, .identity = imageIdentity(session, id) };
        // Bind the same identity through a legitimate, unavailable image result.
        invocation.execute();
        try std.testing.expectEqual(wire.HOST_FAILED, invocation.status);
        try std.testing.expect(std.mem.indexOf(u8, try sdk.borrowedBytes(.{ .ptr = invocation.result.ptr, .len = invocation.result.len }), "unavailable") != null);
        invocation.release();
        try std.testing.expect(invocation.result.ptr == null and invocation.result.len == 0);
        switch (fault) {
            0 => invocation.identity.run_id += 1,
            1 => invocation.identity.session = @ptrFromInt(1),
            2 => invocation.identity.session_id = sdk.bytesView("different-session"),
            3 => try session.close(.session_close),
            else => unreachable,
        }
        invocation.execute();
        try std.testing.expectEqual(wire.HOST_FATAL, invocation.status);
        try std.testing.expect(invocation.result.ptr == null and invocation.result.len == 0);
        fake_core.releaseControlled();
        thread.join();
        work.result.?.deinit();
        try std.testing.expectEqual(@as(usize, 0), network.calls);
        try std.testing.expectEqual(@as(usize, 1), runtime.image_results_created.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), runtime.image_results_released.load(.acquire));
    }
}

const ImageAllocationGate = struct {
    parent: std.mem.Allocator = std.testing.allocator,
    armed: std.atomic.Value(bool) = .init(false),
    entered: std.Io.Semaphore = .{},
    proceed: std.Io.Semaphore = .{},
    watched: ?[]const u8 = null,
    watched_freed: bool = false,
    watched_zero: bool = false,
    fn allocator(self: *@This()) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.armed.swap(false, .acq_rel)) {
            self.entered.post(std.testing.io);
            self.proceed.waitUncancelable(std.testing.io);
        }
        return self.parent.rawAlloc(len, alignment, ra);
    }
    fn resize(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawResize(bytes, alignment, len, ra);
    }
    fn remap(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *@This() = @ptrCast(@alignCast(context));
        return self.parent.rawRemap(bytes, alignment, len, ra);
    }
    fn free(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.watched) |target| if (bytes.ptr == target.ptr and bytes.len == target.len) {
            self.watched_freed = true;
            self.watched_zero = true;
            for (bytes) |byte| if (byte != 0) {
                self.watched_zero = false;
                break;
            };
            self.watched = null;
        };
        self.parent.rawFree(bytes, alignment, ra);
    }
};

test "GenerateImage per-Run credentials are zeroed on every exit including product init" {
    for (0..5) |action| {
        fake_core.reset();
        var observing: ImageAllocationGate = .{};
        var network: ImageNoEffects = .{};
        const runtime = if (action == 4)
            try lifecycle.Runtime.initWithApi(std.testing.io, observing.allocator(), &fake_api, .{ .max_sessions = 1 })
        else
            try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, observing.allocator(), &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRunWithTools(.{ .text = "one frozen image Run" }, .{
            .binding = .{
                .endpoint = "https://image-policy.example.test/v1/images/generations",
                .source = "fixture-source",
                .model = "fixture-image",
                .credential = "owned-run-secret",
                .output = .{ .context = &network, .commit_fn = ImageNoEffects.commit },
            },
            .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform },
        }, null, null, null);
        observing.watched = session.run_image.?.binding.credential;
        switch (action) {
            0 => try session.cancelPreparedRun(id),
            1 => try session.close(.session_close),
            2, 3, 4 => {
                var run = try session.beginRun(id);
                defer run.deinit();
                if (action == 2) _ = try session.requestTermination(id, .{ .interrupted = .user_cancel });
                var terminal = run.execute();
                defer terminal.deinit();
                if (action == 2) try std.testing.expect(terminal.termination_signal.? == .interrupted);
            },
            else => unreachable,
        }
        try std.testing.expect(observing.watched_freed);
        try std.testing.expect(observing.watched_zero);
        try std.testing.expect(session.run_image == null);
        try std.testing.expectEqual(@as(usize, 0), network.calls);
        try std.testing.expectEqual(@as(usize, 0), runtime.image_budget.used.load(.acquire));
        if (action == 4) {
            try std.testing.expect(fake_core.image_tool_seen);
            try std.testing.expect(fake_core.image_tool != null);
        }
    }
}

test "GenerateImage failed per-Run preparation releases copies and leaves the Session reusable" {
    for (0..5) |offset| {
        fake_core.reset();
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var network: ImageNoEffects = .{};
        const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, failing.allocator(), &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const input: lifecycle.ImageGenerationRunInput = .{
            .binding = .{
                .endpoint = "https://image-policy.example.test/v1/images/generations",
                .source = "fixture-source",
                .model = "fixture-image",
                .credential = "owned-run-secret",
                .output = .{ .context = &network, .commit_fn = ImageNoEffects.commit },
            },
            .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform },
        };
        failing.fail_index = failing.alloc_index + offset;
        try std.testing.expectError(error.OutOfMemory, session.prepareRunWithTools(.{ .text = "prepared text" }, input, null, null, null));
        try std.testing.expect(session.run_image == null);
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
        failing.fail_index = std.math.maxInt(usize);
        const next = try session.prepareRunWithTools(.{ .text = "still usable" }, null, null, null, null);
        try session.cancelPreparedRun(next);
        try std.testing.expectEqual(@as(usize, 0), network.calls);
    }
}

test "GenerateImage callback holding lease before registration observes close and sends nothing" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    var gate: ImageAllocationGate = .{};
    var network: ImageNoEffects = .{};
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, gate.allocator(), &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    try session.configureImageGenerationForTesting(.{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &network, .commit_fn = ImageNoEffects.commit } });
    const id = try session.prepareRun(.{ .text = "close registration race" });
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    fake_core.waitRunEntered();
    var invocation: ImageInvocation = .{ .tool = fake_core.image_tool.?, .identity = imageIdentity(session, id) };
    gate.armed.store(true, .release);
    const callback_thread = try std.Thread.spawn(.{}, ImageInvocation.execute, .{&invocation});
    gate.entered.waitUncancelable(std.testing.io);
    const close_thread = try std.Thread.spawn(.{}, fixture.closeOnThread, .{session});
    while (session.snapshot().state != .closing) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    gate.proceed.post(std.testing.io);
    callback_thread.join();
    invocation.release();
    close_thread.join();
    run_thread.join();
    work.result.?.deinit();
    try std.testing.expectEqual(wire.HOST_FAILED, invocation.status);
    try std.testing.expectEqual(@as(usize, 0), network.calls);
    try std.testing.expectEqual(@as(usize, 0), session.generated);
    try std.testing.expectEqual(@as(usize, 0), runtime.image_budget.used.load(.acquire));
}

test "GenerateImage preallocates result before sending and performs no allocation after commit" {
    const Probe = struct {
        allocator: *std.testing.FailingAllocator,
        runtime: *lifecycle.Runtime = undefined,
        body: []const u8,
        requests: usize = 0,
        commits: usize = 0,
        fn fetch(context: ?*anyopaque, _: lifecycle.CompletionHttpRequest, _: *const lifecycle.CompletionCancellation, buffer: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.requests += 1;
            @memcpy(buffer[0..self.body.len], self.body);
            return .{ .status = 200, .body = buffer[0..self.body.len] };
        }
        fn commit(context: *anyopaque, bytes: []const u8, _: lifecycle.ImageGenerationFormat, _: *const lifecycle.CompletionCancellation) lifecycle.ImageGenerationOutputResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.commits += 1;
            // The minimum budget is still held, including result capacity.
            std.testing.expectEqual(self.runtime.image_budget.limit, self.runtime.image_budget.used.load(.acquire)) catch return .{ .failed = .{ .code = .write_failed } };
            std.testing.expect(!self.runtime.image_budget.tryAcquire(std.testing.io, 1)) catch return .{ .failed = .{ .code = .write_failed } };
            // Everything after commit must succeed with all future allocations disabled.
            self.allocator.fail_index = self.allocator.alloc_index;
            return .{ .saved = lifecycle.ImageGenerationReceipt.init("saved.png", bytes.len, .png) catch unreachable };
        }
    };
    const png = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/agent/testdata/generated.png", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(png);
    const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer std.testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);
    const body = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .data = .{.{ .b64_json = b64 }} }, .{});
    defer std.testing.allocator.free(body);
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var probe: Probe = .{ .allocator = &failing, .body = body };
    var limits: lifecycle.ImageGenerationLimits = .{};
    limits.memory_bytes = limits.workingBytes();
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, failing.allocator(), &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &probe, .perform_fn = Probe.fetch }, .limits = limits });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    probe.runtime = runtime;
    const session = try openSession(runtime);
    try session.configureImageGenerationForTesting(.{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &probe, .commit_fn = Probe.commit } });
    const id = try session.prepareRun(.{ .text = "result ownership under pressure" });
    var work: ImageRunWork = .{ .session = session, .id = id };
    const thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    defer {
        failing.fail_index = std.math.maxInt(usize);
        fake_core.releaseControlled();
        thread.join();
        work.result.?.deinit();
    }
    fake_core.waitRunEntered();
    var invocation: ImageInvocation = .{ .tool = fake_core.image_tool.?, .identity = imageIdentity(session, id) };
    failing.fail_index = failing.alloc_index;
    invocation.execute();
    try std.testing.expectEqual(wire.HOST_FAILED, invocation.status);
    try std.testing.expectEqualStrings("{\"status\":\"capacity\"}", try sdk.borrowedBytes(.{ .ptr = invocation.result.ptr, .len = invocation.result.len }));
    try std.testing.expectEqual(@as(usize, 0), probe.requests);
    try std.testing.expectEqual(@as(usize, 0), probe.commits);
    invocation.release();
    failing.fail_index = std.math.maxInt(usize);
    invocation.execute();
    try std.testing.expectEqual(wire.HOST_OK, invocation.status);
    try std.testing.expectEqual(@as(usize, 1), probe.requests);
    try std.testing.expectEqual(@as(usize, 1), probe.commits);
    try std.testing.expect(std.mem.indexOf(u8, try sdk.borrowedBytes(.{ .ptr = invocation.result.ptr, .len = invocation.result.len }), "\"status\":\"saved\"") != null);
    try std.testing.expect(runtime.image_budget.used.load(.acquire) > 0);
    // A retained result leaves too little working memory: the next call
    // waits for it, and sends once it is released.
    failing.fail_index = std.math.maxInt(usize);
    var blocked: ImageInvocation = .{ .tool = invocation.tool, .identity = invocation.identity };
    const blocked_thread = try std.Thread.spawn(.{}, ImageInvocation.execute, .{&blocked});
    waitForImageQueue(runtime, 1);
    try std.testing.expectEqual(@as(usize, 1), probe.requests);
    invocation.release();
    blocked_thread.join();
    try std.testing.expectEqual(wire.HOST_OK, blocked.status);
    try std.testing.expectEqual(@as(usize, 2), probe.requests);
    try std.testing.expectEqual(@as(usize, 2), probe.commits);
    failing.fail_index = std.math.maxInt(usize);
    blocked.release();
    try std.testing.expectEqual(@as(usize, 0), runtime.image_budget.used.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), runtime.image_results_created.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), runtime.image_results_released.load(.acquire));
}

/// Until `count` image calls wait for memory. Polls the queue the calls
/// themselves join; they never leave it without an answer.
fn waitForImageQueue(runtime: *lifecycle.Runtime, count: usize) void {
    while (true) {
        runtime.image_budget.mutex.lockUncancelable(std.testing.io);
        var queued: usize = 0;
        var node = runtime.image_budget.queue.first;
        while (node) |next| : (node = next.next) queued += 1;
        runtime.image_budget.mutex.unlock(std.testing.io);
        if (queued == count) return;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

/// An image endpoint that holds every request until the call is stopped,
/// or, once `answer` is set, answers each with `body`.
const HeldImageTransport = struct {
    body: []const u8,
    requests: std.atomic.Value(usize) = .init(0),
    answer: std.atomic.Value(bool) = .init(false),
    /// Whether a held request may end only when the test lets it, past its
    /// cancellation.
    ignore_cancellation: bool = false,
    released: std.Io.Event = .unset,
    fn perform(context: ?*anyopaque, _: lifecycle.CompletionHttpRequest, token: *const lifecycle.CompletionCancellation, buffer: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        _ = self.requests.fetchAdd(1, .acq_rel);
        if (!self.answer.load(.acquire)) {
            if (self.ignore_cancellation) self.released.waitUncancelable(std.testing.io) else token.wait(std.testing.io);
            return error.Cancelled;
        }
        @memcpy(buffer[0..self.body.len], self.body);
        return .{ .status = 200, .body = buffer[0..self.body.len] };
    }
    fn commit(_: *anyopaque, bytes: []const u8, format: lifecycle.ImageGenerationFormat, _: *const lifecycle.CompletionCancellation) lifecycle.ImageGenerationOutputResult {
        return .{ .saved = lifecycle.ImageGenerationReceipt.init("saved.png", bytes.len, format) catch unreachable };
    }
};

fn imageResponseBody() ![]u8 {
    const png = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/agent/testdata/generated.png", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(png);
    const b64 = try std.testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer std.testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, png);
    return std.json.Stringify.valueAlloc(std.testing.allocator, .{ .data = .{.{ .b64_json = b64 }} }, .{});
}

test "GenerateImage calls beyond the memory wait in turn, however many, and Stop ends the waits without sending" {
    const body = try imageResponseBody();
    defer std.testing.allocator.free(body);
    var network: HeldImageTransport = .{ .body = body };
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    var limits: lifecycle.ImageGenerationLimits = .{};
    // Memory for two calls; nothing else limits how many a Session runs.
    limits.memory_bytes = 2 * limits.workingBytes() + 10_000;
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = HeldImageTransport.perform }, .limits = limits });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    try session.configureImageGenerationForTesting(.{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &network, .commit_fn = HeldImageTransport.commit } });
    const id = try session.prepareRun(.{ .text = "five pictures at once" });
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    fake_core.waitRunEntered();
    var invocations: [7]ImageInvocation = undefined;
    var threads: [7]std.Thread = undefined;
    for (&invocations, &threads) |*invocation, *thread| {
        invocation.* = .{ .tool = fake_core.image_tool.?, .identity = imageIdentity(session, id) };
        thread.* = try std.Thread.spawn(.{}, ImageInvocation.execute, .{invocation});
    }
    // Two send and five wait for memory.
    waitForImageQueue(runtime, 5);
    while (network.requests.load(.acquire) != 2) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    _ = try session.requestTermination(id, .{ .interrupted = .user_cancel });
    for (threads) |thread| thread.join();
    var unknown: usize = 0;
    var cancelled: usize = 0;
    for (&invocations) |*invocation| {
        try std.testing.expectEqual(wire.HOST_FAILED, invocation.status);
        const text = try sdk.borrowedBytes(.{ .ptr = invocation.result.ptr, .len = invocation.result.len });
        // Stopped, not timed out: no reason.
        if (std.mem.eql(u8, text, "{\"status\":\"outcome_unknown\"}")) unknown += 1 else {
            try std.testing.expectEqualStrings("{\"status\":\"cancelled\"}", text);
            cancelled += 1;
        }
        invocation.release();
    }
    try std.testing.expectEqual(@as(usize, 2), unknown);
    try std.testing.expectEqual(@as(usize, 5), cancelled);
    try std.testing.expectEqual(@as(usize, 2), network.requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), session.generated);
    try std.testing.expectEqual(@as(usize, 0), runtime.image_budget.used.load(.acquire));
    fake_core.releaseControlled();
    run_thread.join();
    work.result.?.deinit();
    try std.testing.expectEqual(runtime.image_results_created.load(.acquire), runtime.image_results_released.load(.acquire));
}

test "GenerateImage time spent waiting for memory is not the call's, and a call its deadline ends names a timeout" {
    const body = try imageResponseBody();
    defer std.testing.allocator.free(body);
    var network: HeldImageTransport = .{ .body = body, .ignore_cancellation = true };
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    var limits: lifecycle.ImageGenerationLimits = .{ .timeout_ms = 200 };
    limits.memory_bytes = limits.workingBytes() + 10_000;
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = HeldImageTransport.perform }, .limits = limits });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    try session.configureImageGenerationForTesting(.{ .endpoint = "http://127.0.0.1:1/v1/images/generations", .source = "fixture-source", .model = "fixture-image", .credential = "synthetic-image-key", .output = .{ .context = &network, .commit_fn = HeldImageTransport.commit } });
    const id = try session.prepareRun(.{ .text = "one after the other" });
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    defer {
        fake_core.releaseControlled();
        run_thread.join();
        work.result.?.deinit();
    }
    fake_core.waitRunEntered();
    var first: ImageInvocation = .{ .tool = fake_core.image_tool.?, .identity = imageIdentity(session, id) };
    const first_thread = try std.Thread.spawn(.{}, ImageInvocation.execute, .{&first});
    while (network.requests.load(.acquire) == 0) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    var second: ImageInvocation = .{ .tool = first.tool, .identity = first.identity };
    const second_thread = try std.Thread.spawn(.{}, ImageInvocation.execute, .{&second});
    waitForImageQueue(runtime, 1);
    // The second waits longer than its own deadline before it has memory.
    std.testing.io.sleep(.fromMilliseconds(2 * limits.timeout_ms + 100), .awake) catch {};
    network.answer.store(true, .release);
    network.released.set(std.testing.io);
    first_thread.join();
    try std.testing.expectEqual(wire.HOST_FAILED, first.status);
    try std.testing.expectEqualStrings("{\"status\":\"outcome_unknown\",\"reason\":\"timeout\"}", try sdk.borrowedBytes(.{ .ptr = first.result.ptr, .len = first.result.len }));
    first.release();
    second_thread.join();
    try std.testing.expectEqual(wire.HOST_OK, second.status);
    try std.testing.expect(std.mem.indexOf(u8, try sdk.borrowedBytes(.{ .ptr = second.result.ptr, .len = second.result.len }), "\"status\":\"saved\"") != null);
    second.release();
    try std.testing.expectEqual(@as(usize, 2), network.requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), session.generated);
    try std.testing.expectEqual(@as(usize, 0), runtime.image_budget.used.load(.acquire));
}

/// A Host tool call made from a test thread, with fixed arguments.
const ToolInvocation = struct {
    tool: wire.HostToolV1,
    identity: wire.RunContextV1,
    arguments: []const u8,
    result: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 },
    status: u32 = wire.HOST_FATAL,
    fn execute(self: *@This()) void {
        self.status = self.tool.execute.?(self.tool.ctx, &self.identity, sdk.bytesView(self.arguments), &self.result);
    }
    fn text(self: *const @This()) ![]const u8 {
        return sdk.borrowedBytes(.{ .ptr = self.result.ptr, .len = self.result.len });
    }
    fn release(self: *@This()) void {
        self.tool.release_result.?(self.tool.ctx, &self.result);
    }
};

/// A Session whose Run is under way and may ask for the Office Python and
/// search a knowledge space, and the wakes its Host gets.
const PythonRun = struct {
    wakes: fixture.ControlWakes = .{},
    runtime: *lifecycle.Runtime = undefined,
    session: *lifecycle.Session = undefined,
    work: ImageRunWork = undefined,
    thread: std.Thread = undefined,

    const Call = struct {
        invocation: ToolInvocation,
        thread: std.Thread,
        returned: std.Io.Event = .unset,

        fn execute(self: *Call) void {
            self.invocation.execute();
            self.returned.set(std.testing.io);
        }

        /// A call nobody wakes would keep its Run, and this test, for good.
        fn end(self: *Call, status: u32, text: []const u8) !void {
            self.returned.waitTimeout(std.testing.io, .{ .duration = fixture.WakeWait.limit }) catch @panic("LoadPythonRuntime never returned");
            self.thread.join();
            defer self.invocation.release();
            try std.testing.expectEqual(status, self.invocation.status);
            try std.testing.expectEqualStrings(text, if (self.invocation.result.ptr == null) "" else try self.invocation.text());
        }
    };

    fn read(_: *anyopaque, _: std.mem.Allocator, _: lifecycle.read_office.Arguments, _: *const std.atomic.Value(bool)) lifecycle.read_office.Outcome {
        return .{ .failed = .unavailable };
    }

    /// Finds nothing, and ends only with its Run.
    fn search(_: *anyopaque, _: std.mem.Allocator, _: lifecycle.search_knowledge.Arguments, cancellation: *lifecycle.CompletionCancellation) lifecycle.search_knowledge.Outcome {
        cancellation.wait(std.testing.io);
        return .{ .failed = .cancelled };
    }

    fn init(self: *PythonRun, answered: bool) !void {
        fake_core.reset();
        fake_core.setNextPlan(.controlled);
        self.* = .{};
        self.runtime = try lifecycle.Runtime.initWithApi(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1, .event_ready_notifier = .{ .context = &self.wakes, .notify_fn = fixture.ControlWakes.eventReady } });
        self.session = try openSession(self.runtime);
        self.work = .{ .session = self.session, .id = try self.session.prepareRunWithSchedule(.{ .text = "write a report" }, null, null, null, null, null, null, if (answered) .{ .context = self, .read_fn = read } else null, null, null, .{ .context = self, .search_fn = search }) };
        self.thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&self.work});
        fake_core.waitRunEntered();
    }

    fn deinit(self: *PythonRun) void {
        fake_core.releaseControlled();
        self.thread.join();
        self.work.result.?.deinit();
        self.runtime.shutdown() catch unreachable;
        self.runtime.deinit();
    }

    fn call(self: *PythonRun, target: *Call) !void {
        target.* = .{ .invocation = .{ .tool = fake_core.python_tool.?, .identity = imageIdentity(self.session, self.work.id), .arguments = "{}" }, .thread = undefined };
        target.thread = try std.Thread.spawn(.{}, Call.execute, .{target});
    }

    /// Waits until a call other than `previous` asks and `calls` of them
    /// sleep in the Session: what ends them from then on has to wake them.
    fn waiting(self: *PythonRun, previous: u64, calls: u16) !lifecycle.load_python_runtime.Waiting {
        var wait = self.wakes.begin();
        const seen = while (true) : (try wait.next()) {
            if (self.session.pendingObservation().python) |seen| if (seen.request_id != previous) break seen;
        };
        while (self.session.condition.state.load(.acquire).waiters != calls) std.Thread.yield() catch {};
        return seen;
    }
};

test "LoadPythonRuntime waits for the Host's answer, through one that did not arrive, and asks anew each time" {
    var run: PythonRun = undefined;
    try run.init(true);
    defer run.deinit();
    var calls: [2]PythonRun.Call = undefined;
    try run.call(&calls[0]);
    const first = try run.waiting(0, 1);
    try std.testing.expectEqual(run.work.id, first.run_id);
    // Asked for nothing else: an approval may still come.
    try std.testing.expect(run.session.pendingUiRequest() == null);
    // An answer meant for another call, and one there is no memory for,
    // leave it waiting: the Host's next look finds the same call.
    try run.session.answerPythonRuntime(first.run_id, first.request_id + 1, .{ .status = .declined });
    try run.session.answerPythonRuntime(first.run_id + 1, first.request_id, .{ .status = .declined });
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const kept = run.runtime.allocator;
    run.runtime.allocator = failing.allocator();
    const refused = run.session.answerPythonRuntime(first.run_id, first.request_id, .{ .status = .declined });
    run.runtime.allocator = kept;
    try std.testing.expectError(error.OutOfMemory, refused);
    try std.testing.expectEqual(first, run.session.pendingObservation().python.?);
    // A second call of the same reply waits behind it, then asks for itself.
    try run.call(&calls[1]);
    try std.testing.expectEqual(first, try run.waiting(0, 2));
    try run.session.answerPythonRuntime(first.run_id, first.request_id, .{ .status = .ready, .python = "/managed/python", .version = "2026.12.12" });
    try calls[0].end(wire.HOST_OK, "{\"status\":\"ready\",\"python\":\"/managed/python\",\"version\":\"2026.12.12\"}");
    const second = try run.waiting(first.request_id, 1);
    try run.session.answerPythonRuntime(second.run_id, second.request_id, .{ .status = .declined });
    // Answered, it no longer shows as waiting.
    try std.testing.expect(run.session.pendingObservation().python == null);
    try calls[1].end(wire.HOST_OK, "{\"status\":\"declined\"}");
}

test "a Stop goes before LoadPythonRuntime's answer that came with it" {
    var run: PythonRun = undefined;
    try run.init(true);
    defer run.deinit();
    var calls: [2]PythonRun.Call = undefined;
    for (&calls) |*call| try run.call(call);
    _ = try run.waiting(0, 2);
    // The answer and the Stop both land before the call wakes.
    run.session.lock();
    run.session.python_wait.?.answer = try std.testing.allocator.dupe(u8, "{\"status\":\"declined\"}");
    run.session.termination_signal = .{ .interrupted = .user_cancel };
    run.session.broadcast();
    run.session.unlock();
    for (&calls) |*call| try call.end(wire.HOST_FAILED, "");
    try std.testing.expect(run.session.pendingObservation().python == null);
    _ = try run.session.requestTermination(run.work.id, .{ .interrupted = .user_cancel });
}

test "a Stop, a Host failure and its Session's end wake LoadPythonRuntime and the call behind it, and nobody waits without a Host" {
    for ([_]enum { stop, failure, close }{ .stop, .failure, .close }) |ending| {
        var run: PythonRun = undefined;
        try run.init(true);
        defer run.deinit();
        var calls: [2]PythonRun.Call = undefined;
        for (&calls) |*call| try run.call(call);
        _ = try run.waiting(0, 2);
        switch (ending) {
            .stop => _ = try run.session.requestTermination(run.work.id, .{ .interrupted = .user_cancel }),
            // Another callback of the Run failed: nothing else wakes the wait.
            .failure => run.session.recordTerminationSignal(.{ .callback_failure = .event }),
            .close => try run.session.close(.session_close),
        }
        for (&calls) |*call| try call.end(wire.HOST_FAILED, "");
    }
    var run: PythonRun = undefined;
    try run.init(false);
    defer run.deinit();
    var call: PythonRun.Call = undefined;
    try run.call(&call);
    try call.end(wire.HOST_OK, "{\"status\":\"unavailable\"}");
}

/// A callback in which a Run waits, made from a test thread as Core makes it.
const WaitingCallback = struct {
    const Kind = enum { office, approval, knowledge };

    kind: Kind,
    run: *PythonRun,
    status: u32 = wire.HOST_OK,
    returned: std.Io.Event = .unset,

    fn execute(self: *WaitingCallback) void {
        self.status = self.perform();
        self.returned.set(std.testing.io);
    }

    fn perform(self: *const WaitingCallback) u32 {
        const identity = imageIdentity(self.run.session, self.run.work.id);
        var result: wire.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
        const tool, const arguments = switch (self.kind) {
            .office => .{ fake_core.python_tool.?, "{}" },
            .knowledge => .{ fake_core.knowledge_tool.?, "{\"kb\":\"01234567\",\"query\":\"when\"}" },
            .approval => {
                const raw: *fixture.FakeSession = @ptrCast(@alignCast(self.run.session.raw.?));
                var storage: [2048]u8 = undefined;
                const request = fixture.permissionRequestJson(&storage, raw.session_id[0..raw.session_id_len], self.run.work.id, raw.policy_generation) catch unreachable;
                return raw.callbacks.on_ui_request.?(raw.callbacks.ctx, &identity, sdk.bytesView(request), &result);
            },
        };
        defer tool.release_result.?(tool.ctx, &result);
        return tool.execute.?(tool.ctx, &identity, sdk.bytesView(arguments), &result);
    }

    fn waitsLocked(self: *const WaitingCallback) bool {
        const session = self.run.session;
        return switch (self.kind) {
            .office => session.python_wait != null,
            .approval => session.ui_request_json != null,
            .knowledge => session.knowledge_calls.first != null,
        };
    }

    fn waitUntilWaiting(self: *const WaitingCallback) void {
        while (true) : (std.Thread.yield() catch {}) {
            self.run.session.lock();
            defer self.run.session.unlock();
            if (self.waitsLocked()) return;
        }
    }

    /// Once its own wait is over, whether it went back to Core or sleeps in
    /// the Session again.
    fn returnsAtOnce(self: *const WaitingCallback) bool {
        while (true) : (std.Thread.yield() catch {}) {
            if (self.returned.isSet()) return true;
            self.run.session.lock();
            defer self.run.session.unlock();
            const sleeping = self.run.session.condition.state.load(.acquire);
            if (!self.waitsLocked() and sleeping.waiters == 1 and sleeping.signals == 0) return false;
        }
    }
};

test "a callback that a Stop or its Session's end wakes goes back to Core only once Core has the abort" {
    const Ending = enum { stop, close };
    const End = struct {
        fn perform(session: *lifecycle.Session, run_id: u64, ending: Ending) void {
            switch (ending) {
                .stop => session.requestTermination(run_id, .{ .interrupted = .user_cancel }) catch unreachable,
                .close => session.close(.session_close) catch unreachable,
            }
        }
    };
    // By kind, then by ending. Core would ask the model again after each.
    var early: [3][2]bool = undefined;
    for (std.enums.values(WaitingCallback.Kind), &early) |kind, *of_kind| for (std.enums.values(Ending), of_kind) |ending, *returned| {
        var run: PythonRun = undefined;
        try run.init(true);
        defer run.deinit();
        var abort: fixture.CallbackSignal = .{};
        abort.arm();
        fake_core.abort_gate = &abort;
        var callback: WaitingCallback = .{ .kind = kind, .run = &run };
        const waiting = try std.Thread.spawn(.{}, WaitingCallback.execute, .{&callback});
        callback.waitUntilWaiting();
        const ender = try std.Thread.spawn(.{}, End.perform, .{ run.session, run.work.id, ending });
        abort.waitUntilEntered();
        returned.* = callback.returnsAtOnce();
        abort.markFinished();
        ender.join();
        waiting.join();
        try std.testing.expectEqual(if (kind == .approval) wire.UI_CANCELLED else wire.HOST_FAILED, callback.status);
    };
    try std.testing.expectEqual([3][2]bool{ .{ false, false }, .{ false, false }, .{ false, false } }, early);
}

/// A vision route whose reads the test holds and counts.
const HeldVision = struct {
    /// Reads wait for this; with `stop_only`, only for their cancellation.
    released: std.Io.Event = .unset,
    stop_only: bool = false,
    reads: std.atomic.Value(usize) = .init(0),
    reading: std.atomic.Value(usize) = .init(0),
    most_reading: std.atomic.Value(usize) = .init(0),
    requests: std.atomic.Value(usize) = .init(0),

    fn read(context: *anyopaque, a: std.mem.Allocator, _: []const u8, cancel: *const lifecycle.CompletionCancellation) lifecycle.view_image.Read {
        const self: *@This() = @ptrCast(@alignCast(context));
        _ = self.reads.fetchAdd(1, .acq_rel);
        const now = self.reading.fetchAdd(1, .acq_rel) + 1;
        defer _ = self.reading.fetchSub(1, .acq_rel);
        _ = self.most_reading.fetchMax(now, .acq_rel);
        if (self.stop_only) {
            cancel.wait(std.testing.io);
            return .{ .failed = .cancelled };
        }
        self.released.waitUncancelable(std.testing.io);
        return .{ .image = .{ .format = .png, .bytes = a.dupe(u8, "fixture-image") catch return .{ .failed = .{ .size_limit = .resource } } } };
    }
    fn reply(context: ?*anyopaque, _: lifecycle.CompletionHttpRequest, _: *const lifecycle.CompletionCancellation, _: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        _ = self.requests.fetchAdd(1, .acq_rel);
        return .{ .status = 200, .body = "data: {\"choices\":[{\"finish_reason\":\"stop\",\"delta\":{\"content\":\"A tree\"}}]}\n\n" };
    }
    fn credential(_: *anyopaque, buffer: []u8) ?usize {
        @memcpy(buffer[0..13], "synthetic-key");
        return 13;
    }
    fn input(self: *@This()) lifecycle.view_image.Input {
        return .{
            .target = .{ .provider_id = "fixture-source", .protocol = .openai_chat_completions, .base_url = "https://fixture.example.test/v1/chat/completions", .model = "fixture-vision" },
            .transport = .{ .context = self, .perform_fn = reply },
            .credential = .{ .context = self, .read_fn = credential },
            .context = self,
            .read_fn = read,
        };
    }
};

fn waitForVisionQueue(runtime: *lifecycle.Runtime, count: usize) void {
    while (true) {
        runtime.vision_budget.mutex.lockUncancelable(std.testing.io);
        var queued: usize = 0;
        var node = runtime.vision_budget.queue.first;
        while (node) |next| : (node = next.next) queued += 1;
        runtime.vision_budget.mutex.unlock(std.testing.io);
        if (queued == count) return;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

test "ViewImage calls beyond the memory for reading wait in turn and all describe" {
    const view = lifecycle.view_image;
    for ([_]usize{ 1, 2 }) |reads| {
        var vision: HeldVision = .{};
        var network: ImageNoEffects = .{};
        fake_core.reset();
        fake_core.setNextPlan(.controlled);
        const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1, .vision_memory_bytes = reads * (view.read_bytes + view.call_bytes) }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRunWithVision(.{ .text = "seven pictures" }, null, null, null, null, vision.input());
        var work: ImageRunWork = .{ .session = session, .id = id };
        const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
        fake_core.waitRunEntered();
        var invocations: [7]ToolInvocation = undefined;
        var threads: [7]std.Thread = undefined;
        for (&invocations, &threads) |*invocation, *thread| {
            invocation.* = .{ .tool = fake_core.vision_tool.?, .identity = imageIdentity(session, id), .arguments = "{\"path\":\"a.png\"}" };
            thread.* = try std.Thread.spawn(.{}, ToolInvocation.execute, .{invocation});
        }
        // As many read as the memory holds; the others wait, none fails.
        waitForVisionQueue(runtime, 7 - reads);
        while (vision.reading.load(.acquire) != reads) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        vision.released.set(std.testing.io);
        for (threads) |thread| thread.join();
        for (&invocations) |*invocation| {
            try std.testing.expectEqual(wire.HOST_OK, invocation.status);
            try std.testing.expect(std.mem.indexOf(u8, try invocation.text(), "A tree") != null);
            invocation.release();
        }
        try std.testing.expectEqual(@as(usize, 7), vision.reads.load(.acquire));
        try std.testing.expectEqual(reads, vision.most_reading.load(.acquire));
        try std.testing.expectEqual(@as(usize, 7), vision.requests.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), runtime.vision_budget.used.load(.acquire));
        fake_core.releaseControlled();
        run_thread.join();
        work.result.?.deinit();
    }
    // Less than one call's share is no Runtime at all.
    var network: ImageNoEffects = .{};
    try std.testing.expectError(error.InvalidLimits, lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1, .vision_memory_bytes = view.read_bytes + view.call_bytes - 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } }));
}

test "ViewImage Stop ends the reads and the waits for memory, and nothing is described" {
    const view = lifecycle.view_image;
    var vision: HeldVision = .{ .stop_only = true };
    var network: ImageNoEffects = .{};
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1, .vision_memory_bytes = 2 * (view.read_bytes + view.call_bytes) }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRunWithVision(.{ .text = "four pictures" }, null, null, null, null, vision.input());
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    fake_core.waitRunEntered();
    var invocations: [4]ToolInvocation = undefined;
    var threads: [4]std.Thread = undefined;
    for (&invocations, &threads, 0..) |*invocation, *thread, index| {
        invocation.* = .{ .tool = fake_core.vision_tool.?, .identity = imageIdentity(session, id), .arguments = "{\"path\":\"a.png\"}" };
        thread.* = try std.Thread.spawn(.{}, ToolInvocation.execute, .{invocation});
        // The two that read are the Run's first calls and the two that wait
        // come after them, so the Stop reaches a reader first: one that gives
        // its room back while a call that waits for it is still to be
        // stopped. A waiting call must not take that room.
        if (index == 1) while (vision.reading.load(.acquire) != 2) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    waitForVisionQueue(runtime, 2);
    _ = try session.requestTermination(id, .{ .interrupted = .user_cancel });
    for (threads) |thread| thread.join();
    for (&invocations) |*invocation| {
        try std.testing.expectEqual(wire.HOST_FAILED, invocation.status);
        try std.testing.expectEqualStrings("{\"status\":\"cancelled\"}", try invocation.text());
        invocation.release();
    }
    try std.testing.expectEqual(@as(usize, 2), vision.reads.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), vision.requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), runtime.vision_budget.used.load(.acquire));
    fake_core.releaseControlled();
    run_thread.join();
    work.result.?.deinit();
}

/// A Metask video gateway whose job completes at once, with a fault on the
/// first create request, and the output that saves what it streams.
const JobGateway = struct {
    const mp4 = "\x00\x00\x00\x10ftypisom\x00\x00\x00\x00";
    const mp3 = "ID3\x04\x00\x00\x00\x00\x00\x00\xff\xfb\x90\x64";
    tool: enum { video, audio } = .video,
    first_create: enum { answered, not_sent, lost } = .answered,
    /// Answered create requests are held until this many have arrived.
    together: usize = 1,
    lengths: @FieldType(lifecycle.MediaJobInput, "lengths") = @splat(@splat(0)),
    /// What the last create request asked for.
    duration: std.atomic.Value(u32) = .init(0),
    creates: std.atomic.Value(usize) = .init(0),
    answered: std.atomic.Value(usize) = .init(0),
    saved: std.atomic.Value(usize) = .init(0),
    arrived: std.Io.Event = .unset,

    fn perform(context: ?*anyopaque, request: lifecycle.CompletionHttpRequest, _: *const lifecycle.CompletionCancellation, buffer: []u8) lifecycle.CompletionTransportError!lifecycle.CompletionTransportResponse {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (request.method == .post) {
            const index = self.creates.fetchAdd(1, .acq_rel);
            if (self.tool == .video) {
                const asked = std.json.parseFromSlice(struct { parameters: struct { duration: u32 } }, std.testing.allocator, request.body, .{ .ignore_unknown_fields = true }) catch return error.Unexpected;
                defer asked.deinit();
                self.duration.store(asked.value.parameters.duration, .release);
            }
            if (index == 0) switch (self.first_create) {
                .answered => {},
                .not_sent => {
                    request.evidence.?.* = .{ .send = .not_sent };
                    return error.ConnectFailed;
                },
                .lost => return error.ReadFailed,
            };
            if (self.answered.fetchAdd(1, .acq_rel) + 1 >= self.together) self.arrived.set(std.testing.io) else self.arrived.waitUncancelable(std.testing.io);
            const body = switch (self.tool) {
                .video => "{\"task_id\":\"video_fixture\",\"status\":\"completed\"}",
                .audio => "{\"id\":\"aud_fixture\",\"status\":\"completed\",\"files\":[{\"type\":\"audio\",\"role\":\"audio\",\"url\":\"https://files.example.test/a.mp3\"}]}",
            };
            @memcpy(buffer[0..body.len], body);
            return .{ .status = 200, .body = buffer[0..body.len] };
        }
        const stream = request.stream orelse return error.Unexpected;
        // Only the gateway is told whose request it is.
        if ((request.headers.len != 0) != (self.tool == .video)) return error.Unexpected;
        const bytes = if (self.tool == .video) mp4 else mp3;
        var reader: std.Io.Reader = .fixed(bytes);
        stream.receive_fn(stream.context, if (self.tool == .video) "video/mp4" else null, bytes.len, &reader);
        return .{ .status = 200, .body = &.{} };
    }
    fn commit(context: *anyopaque, _: *const lifecycle.MediaJobId, file: ?*std.Io.Reader, _: ?u64, _: *const lifecycle.CompletionCancellation) lifecycle.MediaJobOutcome {
        const self: *@This() = @ptrCast(@alignCast(context));
        const reader = file orelse return .{ .failed = .unavailable };
        const size = reader.discardRemaining() catch return .{ .failed = .{ .output_failed = .filesystem } };
        var name: [32]u8 = undefined;
        const index = self.saved.fetchAdd(1, .acq_rel);
        const path = std.fmt.bufPrint(&name, "clips/{d}.{s}", .{ index, if (self.tool == .video) "mp4" else "mp3" }) catch unreachable;
        return .{ .saved = lifecycle.MediaJobReceipt.init(path, size) catch return .{ .failed = .{ .output_failed = .filesystem } } };
    }
    fn credential(_: *anyopaque, buffer: []u8) ?usize {
        @memcpy(buffer[0..13], "synthetic-key");
        return 13;
    }
    fn input(self: *@This()) lifecycle.MediaJobInput {
        return .{
            .endpoint = if (self.tool == .video) "https://gateway.example.test/v1/videos" else "https://gateway.example.test/v1/audio/generations",
            .source = "fixture-source",
            .model = "fixture-model",
            .lengths = self.lengths,
            .credential = .{ .context = self, .read_fn = credential },
            .transport = .{ .context = self, .perform_fn = perform },
            .output = .{ .context = self, .commit_fn = commit },
            .poll_interval_ms = 1,
            .max_poll_backoff_ms = 1,
        };
    }
    fn prepare(self: *@This(), session: *lifecycle.Session, text: []const u8) !u64 {
        const job = self.input();
        const video = self.tool == .video;
        return session.prepareRunWithSchedule(.{ .text = text }, null, null, null, if (video) job else null, if (video) null else job, null, null, null, null, null);
    }
    fn coreTool(self: *const @This()) wire.HostToolV1 {
        return if (self.tool == .video) fake_core.video_tool.? else fake_core.audio_tool.?;
    }
};

fn expectSecondJob(tool: @FieldType(JobGateway, "tool"), first: @FieldType(JobGateway, "first_create"), statuses: [2][]const u8, creates: usize, saved: usize) !void {
    var gateway: JobGateway = .{ .tool = tool, .first_create = first };
    var network: ImageNoEffects = .{};
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try gateway.prepare(session, "two clips");
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    defer {
        fake_core.releaseControlled();
        run_thread.join();
        work.result.?.deinit();
    }
    fake_core.waitRunEntered();
    for (statuses) |status| {
        var invocation: ToolInvocation = .{ .tool = gateway.coreTool(), .identity = imageIdentity(session, id), .arguments = "{\"prompt\":\"a clip\"}" };
        invocation.execute();
        // A status alone is the whole result; others say more.
        if (std.mem.endsWith(u8, status, "}"))
            try std.testing.expectEqualStrings(status, try invocation.text())
        else
            try std.testing.expect(std.mem.startsWith(u8, try invocation.text(), status));
        invocation.release();
    }
    try std.testing.expectEqual(creates, gateway.creates.load(.acquire));
    try std.testing.expectEqual(saved, gateway.saved.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), runtime.media_job_results_outstanding.load(.acquire));
}

test "GenerateVideo and GenerateAudio submit again after a saved file and after one that was not sent" {
    for ([_]@FieldType(JobGateway, "tool"){ .video, .audio }) |tool| {
        try expectSecondJob(tool, .answered, .{ "{\"status\":\"saved\"", "{\"status\":\"saved\"" }, 2, 2);
        try expectSecondJob(tool, .not_sent, .{ "{\"status\":\"not_sent\"}", "{\"status\":\"saved\"" }, 2, 1);
    }
}

test "GenerateVideo and GenerateAudio do not submit again after a job whose outcome is unknown, and say why" {
    for ([_]@FieldType(JobGateway, "tool"){ .video, .audio }) |tool| try expectSecondJob(tool, .lost, .{ "{\"status\":\"outcome_unknown\",\"reason\":\"timeout\"}", "{\"status\":\"not_sent\",\"reason\":\"previous_outcome_unknown\",\"message\":" }, 1, 0);
}

test "GenerateVideo sends nothing for a length the model does not make, and the turn has lost nothing by it" {
    var gateway: JobGateway = .{};
    gateway.lengths[0] = .{ 4, 15 };
    var network: ImageNoEffects = .{};
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try gateway.prepare(session, "clips of several lengths");
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    defer {
        fake_core.releaseControlled();
        run_thread.join();
        work.result.?.deinit();
    }
    fake_core.waitRunEntered();
    const unsupported = "{\"status\":\"not_sent\",\"reason\":\"duration_unsupported\",\"duration_seconds\":\"4-15\"}";
    const Call = struct { arguments: []const u8, text: []const u8, duration: ?u32 = null };
    var creates: usize = 0;
    for ([_]Call{
        .{ .arguments = "{\"prompt\":\"a clip\",\"duration_seconds\":3}", .text = unsupported },
        .{ .arguments = "{\"prompt\":\"a clip\",\"duration_seconds\":16}", .text = unsupported },
        .{ .arguments = "{\"prompt\":\"a clip\",\"aspect_ratio\":\"2:1\"}", .text = "{\"status\":\"invalid_arguments\"}" },
        .{ .arguments = "{\"prompt\":\"a clip\",\"duration_seconds\":4}", .text = "{\"status\":\"saved\"", .duration = 4 },
        .{ .arguments = "{\"prompt\":\"a clip\",\"duration_seconds\":1800}", .text = unsupported },
        .{ .arguments = "{\"prompt\":\"a clip\",\"duration_seconds\":15}", .text = "{\"status\":\"saved\"", .duration = 15 },
        .{ .arguments = "{\"prompt\":\"a clip\"}", .text = "{\"status\":\"saved\"", .duration = 5 },
    }) |call| {
        const held = session.generated;
        var invocation: ToolInvocation = .{ .tool = gateway.coreTool(), .identity = imageIdentity(session, id), .arguments = call.arguments };
        invocation.execute();
        defer invocation.release();
        try std.testing.expect(std.mem.startsWith(u8, try invocation.text(), call.text));
        if (call.duration) |duration| {
            creates += 1;
            try std.testing.expectEqual(duration, gateway.duration.load(.acquire));
        }
        try std.testing.expectEqual(held + @intFromBool(call.duration != null), session.generated);
        try std.testing.expectEqual(creates, gateway.creates.load(.acquire));
    }
    try std.testing.expect(!session.video_jobs.uncertain);
}

test "a video job whose outcome is unknown does not hold back an audio job" {
    var videos: JobGateway = .{ .first_create = .lost };
    var audio: JobGateway = .{ .tool = .audio };
    var network: ImageNoEffects = .{};
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRunWithSchedule(.{ .text = "a clip and its narration" }, null, null, null, videos.input(), audio.input(), null, null, null, null, null);
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    defer {
        fake_core.releaseControlled();
        run_thread.join();
        work.result.?.deinit();
    }
    fake_core.waitRunEntered();
    const expected = [_]struct { *const JobGateway, []const u8 }{
        .{ &videos, "{\"status\":\"outcome_unknown\"" },
        .{ &audio, "{\"status\":\"saved\"" },
        .{ &videos, "{\"status\":\"not_sent\",\"reason\":\"previous_outcome_unknown\"," },
        .{ &audio, "{\"status\":\"saved\"" },
    };
    for (expected) |call| {
        var invocation: ToolInvocation = .{ .tool = call[0].coreTool(), .identity = imageIdentity(session, id), .arguments = "{\"prompt\":\"a clip\"}" };
        invocation.execute();
        try std.testing.expect(std.mem.startsWith(u8, try invocation.text(), call[1]));
        invocation.release();
    }
    try std.testing.expectEqual(@as(usize, 1), videos.creates.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), audio.saved.load(.acquire));
}

test "GenerateVideo and GenerateAudio calls of one Session run side by side" {
    for ([_]@FieldType(JobGateway, "tool"){ .video, .audio }) |tool| try expectJobsSideBySide(tool);
}

fn expectJobsSideBySide(tool: @FieldType(JobGateway, "tool")) !void {
    var gateway: JobGateway = .{ .tool = tool, .together = 3 };
    var network: ImageNoEffects = .{};
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try lifecycle.Runtime.initImageGenerationWithApiForTesting(std.testing.io, std.testing.allocator, &fake_api, .{ .max_sessions = 1 }, .{ .transport = .{ .context = &network, .perform_fn = ImageNoEffects.perform } });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try gateway.prepare(session, "three clips at once");
    var work: ImageRunWork = .{ .session = session, .id = id };
    const run_thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&work});
    defer {
        fake_core.releaseControlled();
        run_thread.join();
        work.result.?.deinit();
    }
    fake_core.waitRunEntered();
    // Each create request is held until all three have arrived.
    var invocations: [3]ToolInvocation = undefined;
    var threads: [3]std.Thread = undefined;
    for (&invocations, &threads) |*invocation, *thread| {
        invocation.* = .{ .tool = gateway.coreTool(), .identity = imageIdentity(session, id), .arguments = "{\"prompt\":\"a clip\"}" };
        thread.* = try std.Thread.spawn(.{}, ToolInvocation.execute, .{invocation});
    }
    for (threads) |thread| thread.join();
    for (&invocations) |*invocation| {
        try std.testing.expectEqual(wire.HOST_OK, invocation.status);
        invocation.release();
    }
    try std.testing.expectEqual(@as(usize, 3), gateway.saved.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), session.generated);
}

test "active input correlates adoption before receipt and never changes the Run" {
    const Mode = struct { adopt: bool, omit_event: bool = false, fail_run: bool = false };
    for ([_]Mode{ .{ .adopt = false }, .{ .adopt = true }, .{ .adopt = true, .omit_event = true }, .{ .adopt = true, .fail_run = true } }) |mode| {
        fake_core.reset();
        fake_core.input_enabled = true;
        fake_core.adopt_input_before_receipt = mode.adopt;
        fake_core.omit_input_adopted_event = mode.omit_event;
        if (mode.fail_run) fake_core.forced_input_run_status = wire.STATUS_RESOURCE_LIMIT;
        fake_core.setNextPlan(.controlled);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const session = try openSession(runtime);
        const run_id = try submitSession(session, "original");
        fake_core.waitRunEntered();
        const handle = lifecycle.RunControl{ .block = session.control_block, .run_id = run_id, .generation = session.active_run_generation };
        var lease = handle.tryAcquireLease().?;
        defer lease.deinit();
        // The fake announces run entry before the starting callback is delivered.
        while (!lease.inputObservation().ready) std.Thread.yield() catch {};
        try std.testing.expectEqual(lifecycle.InputSubmission{ .accepted = 1 }, lease.submitInput(77, "new constraint"));
        try std.testing.expectEqual(lifecycle.InputSubmission{ .rejected = .invalid_input }, lease.submitInput(77, "duplicate"));
        try std.testing.expectEqual(!mode.adopt or mode.omit_event, lease.inputObservation().blocksAutomaticAllow());
        fake_core.forced_input_status = wire.STATUS_RESOURCE_LIMIT;
        try std.testing.expectEqual(lifecycle.InputSubmission{ .rejected = .resource_limit }, lease.submitInput(78, "refused"));
        fake_core.forced_input_status = null;
        fake_core.releaseControlled();
        try session.waitRun(run_id);
        var terminal = takeTestTerminal(session, run_id);
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, if (mode.fail_run) .abi_status else null), terminal.failure);
        try std.testing.expectEqual(@as(u32, 1), terminal.input_counts.?.accepted);
        try std.testing.expectEqual(@as(u32, @intFromBool(mode.adopt)), terminal.input_counts.?.adopted);
        try std.testing.expectEqual(lifecycle.InputSubmission{ .rejected = .too_late }, lease.submitInput(79, "late"));
        try std.testing.expectEqual(@as(usize, 1), fake_core.run_calls);
    }
}

test "active input rejects a lease before Core startup without retaining the message" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "root" });
    var run = try session.beginRun(id);
    var lease = run.control().tryAcquireLease().?;
    try std.testing.expectEqual(lifecycle.InputSubmission{ .rejected = .not_ready }, lease.submitInput(1, "early"));
    lease.deinit();
    var terminal = run.execute();
    terminal.deinit();
    run.deinit();
}

test "active input call must return before Run completion is published" {
    fake_core.reset();
    fake_core.input_enabled = true;
    var signal: CallbackSignal = .{};
    signal.arm();
    fake_core.input_signal = &signal;
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const id = try submitSession(session, "root");
    fake_core.waitRunEntered();
    const handle = lifecycle.RunControl{ .block = session.control_block, .run_id = id, .generation = session.active_run_generation };
    var lease = handle.tryAcquireLease().?;
    defer lease.deinit();
    while (!lease.inputObservation().ready) std.Thread.yield() catch {};
    const Submission = struct {
        lease: *const lifecycle.RunControlLease,
        result: lifecycle.InputSubmission = .unknown,
        fn run(self: *@This()) void {
            self.result = self.lease.submitInput(1, "still in SDK");
        }
    };
    var submission: Submission = .{ .lease = &lease };
    const thread = try std.Thread.spawn(.{}, Submission.run, .{&submission});
    signal.waitUntilEntered();
    fake_core.releaseControlled();
    // Observe the worker after it has closed input admission, not after a sleep.
    while (true) {
        session.lock();
        const running = session.core_call_in_progress;
        const done = session.run_done;
        session.unlock();
        try std.testing.expect(!done);
        if (!running) break;
        std.Thread.yield() catch {};
    }
    try std.testing.expect(lease.inputObservation().submitting);
    try std.testing.expect(!lease.inputObservation().ready);
    signal.markFinished();
    thread.join();
    try std.testing.expectEqual(lifecycle.InputSubmission{ .accepted = 1 }, submission.result);
    try session.waitRun(id);
    var terminal = takeTestTerminal(session, id);
    defer terminal.deinit();
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(@as(u32, 1), terminal.input_counts.?.accepted);
    try std.testing.expectEqual(@as(u32, 0), terminal.input_counts.?.adopted);
}

test "recovery capacity observation counts only an owned route scheduled for release" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    try std.testing.expect(runtime.restoreAdmission(null) == .available);
    try std.testing.expect(runtime.restoreAdmission(0) != .available);
    try std.testing.expectEqual(.unavailable, runtime.restoreAdmission(std.math.maxInt(u64)));
    const session = try openSession(runtime);
    const route = session.id;
    try std.testing.expect(runtime.restoreAdmission(null) != .available);
    try std.testing.expect(runtime.restoreAdmission(route) == .available);
    try std.testing.expect(runtime.restoreAdmission(route + 1) != .available);
    // Neither a refresh nor an apply of the connectors holds a restore back.
    for ([_]@TypeOf(runtime.mcp_operation.phase){ .refresh, .apply }) |phase| {
        runtime.mcp_operation.phase = phase;
        try std.testing.expectEqual(.available, runtime.restoreAdmission(route));
        try std.testing.expectEqual(.capacity_reached, runtime.restoreAdmission(null));
    }
    runtime.mcp_operation.phase = .idle;
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    try std.testing.expect(runtime.restoreAdmission(route) != .available);
    try std.testing.expect(runtime.restoreAdmission(null) == .available);
    const next = try openSession(runtime);
    try std.testing.expect(runtime.restoreAdmission(route) != .available);
    try std.testing.expect(runtime.restoreAdmission(next.id) == .available);
    const next_route = next.id;
    try runtime.shutdown();
    try std.testing.expect(runtime.restoreAdmission(null) != .available);
    try std.testing.expect(runtime.restoreAdmission(next_route) != .available);
}

const CheckpointCollector = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,
    result: lifecycle.CheckpointSinkWriteResult = .ok,

    fn sink(self: *CheckpointCollector) lifecycle.CheckpointSink {
        return .{ .context = self, .write_fn = write };
    }

    fn write(context: ?*anyopaque, chunk: []const u8) lifecycle.CheckpointSinkWriteResult {
        const self: *CheckpointCollector = @ptrCast(@alignCast(context orelse return .contract_failed));
        if (self.result != .ok) return self.result;
        if (chunk.len > self.bytes.len - self.len) return .io_failed;
        @memcpy(self.bytes[self.len..][0..chunk.len], chunk);
        self.len += chunk.len;
        return .ok;
    }
};

const CheckpointRestoreSource = struct {
    bytes: []const u8,
    offset: usize = 0,
    max_read: usize = 3,
    cancelled: bool = false,

    fn source(self: *CheckpointRestoreSource) lifecycle.CheckpointSource {
        return .{ .context = self, .read_fn = read };
    }

    fn read(context: ?*anyopaque, destination: []u8) lifecycle.CheckpointSourceReadResult {
        const self: *CheckpointRestoreSource = @ptrCast(@alignCast(context.?));
        if (self.cancelled) return .cancelled;
        if (self.offset == self.bytes.len) return .eof;
        const count = @min(
            @min(destination.len, self.max_read),
            self.bytes.len - self.offset,
        );
        @memcpy(destination[0..count], self.bytes[self.offset..][0..count]);
        self.offset += count;
        return .{ .bytes = count };
    }
};

const checkpoint_test_limits: lifecycle.CheckpointLimits = .{
    .hard_bytes = 1024,
    .max_section_bytes = 1024,
    .max_string_bytes = 512,
    .max_messages = 32,
    .max_blocks_per_message = 16,
    .chunk_bytes = 512,
};

const session_protocol_cases = [_]struct {
    protocol: lifecycle.Protocol,
    provider_code: u32,
    protocol_code: u32,
}{
    .{ .protocol = .openai_responses, .provider_code = wire.PROVIDER_OPENAI, .protocol_code = wire.OPENAI_PROTOCOL_RESPONSES },
    .{ .protocol = .openai_chat_completions, .provider_code = wire.PROVIDER_OPENAI, .protocol_code = wire.PROTOCOL_DEFAULT },
    .{ .protocol = .anthropic_messages, .provider_code = wire.PROVIDER_ANTHROPIC, .protocol_code = wire.PROTOCOL_DEFAULT },
    .{ .protocol = .gemini_native, .provider_code = wire.PROVIDER_GEMINI, .protocol_code = wire.PROTOCOL_DEFAULT },
};

fn fixtureModelBinding(protocol: lifecycle.Protocol) lifecycle.ModelBinding {
    return .{
        .target = .{
            .provider_id = "fixture-provider",
            .protocol = protocol,
            .base_url = "",
            .model = "fixture-model",
        },
        .credential = "fixture-secret",
    };
}

fn restoreOptions(
    source: lifecycle.CheckpointSource,
    logical_session_id: []const u8,
    last_run_id: u64,
    last_compact_id: u64,
) lifecycle.SessionRestoreOptions {
    const workspace_root = if (std.fs.path.sep == '\\') "C:\\tmp\\metawork-gate2" else "/tmp/metawork-gate2";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    return .{
        .session = .{
            .task_id = test_task_id,
            .binding_epoch = test_binding_epoch,
            .model_binding = fixtureModelBinding(.anthropic_messages),
            .permission_mode = .default,
            .shell_policy = .disabled,
            .workspace = .{
                .canonical_root = workspace_root,
                .trust = .{ .temporary = temporary_root },
            },
            .operation_id_floor = .{
                .last_run_id = last_run_id,
                .last_compact_id = last_compact_id,
            },
        },
        .checkpoint_limits = checkpoint_test_limits,
        .source = source,
        .expectation = .{
            .logical_session_id = logical_session_id,
            .checkpoint_generation = 3,
            .last_run_id = last_run_id,
            .last_compact_id = last_compact_id,
            .model = "fixture-model",
        },
    };
}

const McpFixtureTransport = struct {
    deinits: usize = 0,
    fn descriptor(self: *McpFixtureTransport) lifecycle.McpTransport {
        return .{ .context = self, .open_fn = open, .request_fn = request, .notify_fn = notify, .close_fn = close };
    }
    fn open(context: *anyopaque, _: lifecycle.McpPurpose, _: lifecycle.McpEra, _: u32) lifecycle.McpOpenOutcome {
        return .{ .connection = context };
    }
    fn request(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: u32, _: lifecycle.McpCancellation) lifecycle.McpExchangeOutcome {
        return .{ .failure = .fatal };
    }
    fn notify(_: *anyopaque, _: []const u8, _: u32, _: lifecycle.McpCancellation) ?lifecycle.McpTransportFailure {
        return .fatal;
    }
    fn close(_: *anyopaque) void {}
    fn deinit(raw: *anyopaque) void {
        const self: *McpFixtureTransport = @ptrCast(@alignCast(raw));
        self.deinits += 1;
    }
};

const CanonicalUnavailableMcpTransport = struct {
    opens: std.atomic.Value(usize) = .init(0),

    fn descriptor(self: *CanonicalUnavailableMcpTransport) lifecycle.McpTransport {
        return .{ .context = self, .open_fn = open, .request_fn = request, .notify_fn = notify, .close_fn = close };
    }
    fn open(context: *anyopaque, _: lifecycle.McpPurpose, _: lifecycle.McpEra, _: u32) lifecycle.McpOpenOutcome {
        const self: *CanonicalUnavailableMcpTransport = @ptrCast(@alignCast(context));
        _ = self.opens.fetchAdd(1, .acq_rel);
        return .{ .failure = .network };
    }
    fn request(_: *anyopaque, _: std.mem.Allocator, _: []const u8, _: u32, _: lifecycle.McpCancellation) lifecycle.McpExchangeOutcome {
        return .{ .failure = .fatal };
    }
    fn notify(_: *anyopaque, _: []const u8, _: u32, _: lifecycle.McpCancellation) ?lifecycle.McpTransportFailure {
        return .fatal;
    }
    fn close(_: *anyopaque) void {}
    fn deinit(_: *anyopaque) void {}
};

test "canonical AgentCore refresh invokes the Host MCP connector and returns a bounded unavailable catalog" {
    var transport: CanonicalUnavailableMcpTransport = .{};
    var transport_owner = lifecycle.McpTransportOwner.init(
        transport.descriptor(),
        CanonicalUnavailableMcpTransport.deinit,
    );
    var input = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 1, &.{.{
        .id = "offline",
        .transport_owner = &transport_owner,
        .transport = .streamable_http,
        .namespace = "offline",
        .client_name = "MetaWork",
        .client_version = "test",
        .timeout_ms = 100,
        .configuration_fingerprint = [_]u8{1} ** 32,
    }});
    defer input.deinit();
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{
        .max_sessions = 1,
        .mcp_input = &input,
    });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    try std.testing.expectEqual(@as(usize, 0), transport.opens.load(.acquire));
    const activation = switch (try runtime.activateMcp()) {
        .activated => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer activation.deinit();
    try std.testing.expect(transport.opens.load(.acquire) > 0);
    try std.testing.expectEqual(lifecycle.McpActivationState.unavailable, activation.state());
    try std.testing.expectEqual(@as(usize, 0), activation.catalogServers().len);
    try std.testing.expect(activation.catalogIssues().len > 0);
    try std.testing.expectEqualDeep(
        lifecycle.mcpBindingIdentity("offline"),
        activation.catalogIssues()[0].binding_identity,
    );
}

test "canonical AgentCore accepts an empty complete MCP Session replacement" {
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{
        .max_sessions = 1,
    });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const workspace_root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(workspace_root);
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .explicitly_trusted,
        },
        .canonical_user_home = workspace_root,
        .workspace_epoch = "canonical-mcp-empty-replacement",
    });
    try session.updateMcpSelection(null);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
}

test "MCP Runtime takes one complete input and activation publishes unavailable health" {
    fake_core.reset();
    var transport: McpFixtureTransport = .{};
    var transport_owner = lifecycle.McpTransportOwner.init(
        transport.descriptor(),
        McpFixtureTransport.deinit,
    );
    var input = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 1, &.{.{
        .id = "fixture",
        .transport_owner = &transport_owner,
        .transport = .stdio,
        .namespace = "fixture",
        .client_name = "MetaWork",
        .client_version = "test",
        .timeout_ms = 1000,
        .configuration_fingerprint = [_]u8{1} ** 32,
    }});
    defer input.deinit();
    const runtime = try createTestRuntime(.{
        .max_sessions = 1,
        .mcp_input = &input,
    });
    const activation = switch (try runtime.activateMcp()) {
        .activated => |value| value,
        else => return error.TestUnexpectedResult,
    };
    defer activation.deinit();
    try std.testing.expectEqual(lifecycle.McpActivationState.unavailable, activation.state());
    try std.testing.expectEqual(@as(usize, 1), activation.serverHealth().len);
    try std.testing.expectEqual(
        lifecycle.McpActivationServerState.unavailable,
        activation.serverHealth()[0].state,
    );
    try std.testing.expectEqual(@as(?*lifecycle.McpSelection, null), activation.takeSelection());
    fake_core.forceNextMcpRefreshStatus(wire.STATUS_CORE_ERROR);
    switch (try runtime.activateMcp()) {
        .unavailable => |reason| try std.testing.expectEqual(
            lifecycle.McpActivationUnavailableReason.refresh_failed,
            reason,
        ),
        else => return error.TestUnexpectedResult,
    }
    try runtime.shutdown();
    runtime.deinit();
    fake_core.lock();
    const count = fake_core.mcp_server_count;
    const valid = fake_core.mcp_descriptor_valid;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(valid);
}

test "MCP empty Runtime accepts the initial declarative configuration apply" {
    fake_core.reset();
    const runtime = try lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &fake_api,
        .{ .max_sessions = 1 },
    );
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var transport: McpFixtureTransport = .{};
    var owner = lifecycle.McpTransportOwner.init(
        transport.descriptor(),
        McpFixtureTransport.deinit,
    );
    var replacement = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 1, &.{.{
        .id = "initial",
        .transport_owner = &owner,
        .transport = .stdio,
        .namespace = "initial",
        .client_name = "MetaWork",
        .client_version = "test",
        .timeout_ms = 100,
        .configuration_fingerprint = [_]u8{1} ** 32,
    }});
    defer replacement.deinit();
    try std.testing.expectEqual(
        lifecycle.McpConfigurationApplyOutcome.applied,
        try runtime.applyMcpConfiguration(&replacement),
    );
    try std.testing.expectEqual(@as(usize, 1), fake_core.mcp_configuration_applies);
    try std.testing.expectEqual(@as(usize, 1), fake_core.last_mcp_apply_server_count);

    try std.testing.expect(replacement.servers == null);
    const activation = switch (try runtime.activateMcp()) {
        .activated => |value| value,
        else => return error.TestUnexpectedResult,
    };
    activation.deinit();
}

test "MCP Runtime declaratively applies a replacement configuration" {
    fake_core.reset();
    var first_transport: McpFixtureTransport = .{};
    var first_owner = lifecycle.McpTransportOwner.init(
        first_transport.descriptor(),
        McpFixtureTransport.deinit,
    );
    var initial = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 1, &.{.{
        .id = "first",
        .transport_owner = &first_owner,
        .transport = .stdio,
        .namespace = "first",
        .client_name = "MetaWork",
        .client_version = "test",
        .timeout_ms = 100,
        .configuration_fingerprint = [_]u8{1} ** 32,
    }});
    defer initial.deinit();
    const runtime = try lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &fake_api,
        .{
            .max_sessions = 1,
            .mcp_input = &initial,
        },
    );
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }

    var second_transport: McpFixtureTransport = .{};
    var second_owner = lifecycle.McpTransportOwner.init(
        second_transport.descriptor(),
        McpFixtureTransport.deinit,
    );
    var replacement = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 2, &.{.{
        .id = "second",
        .transport_owner = &second_owner,
        .transport = .stdio,
        .namespace = "second",
        .client_name = "MetaWork",
        .client_version = "test",
        .timeout_ms = 100,
        .configuration_fingerprint = [_]u8{2} ** 32,
    }});
    defer replacement.deinit();
    try std.testing.expectEqual(
        lifecycle.McpConfigurationApplyOutcome.applied,
        try runtime.applyMcpConfiguration(&replacement),
    );
    try std.testing.expectEqual(@as(usize, 1), fake_core.mcp_configuration_applies);
    try std.testing.expectEqual(@as(usize, 1), fake_core.last_mcp_apply_server_count);

    var rejected_transport: McpFixtureTransport = .{};
    try std.testing.expect(replacement.servers == null);
    try std.testing.expectEqual(@as(usize, 0), second_transport.deinits);
    var rejected_owner = lifecycle.McpTransportOwner.init(
        rejected_transport.descriptor(),
        McpFixtureTransport.deinit,
    );
    var rejected = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 3, &.{.{
        .id = "rejected",
        .transport_owner = &rejected_owner,
        .transport = .stdio,
        .namespace = "rejected",
        .client_name = "MetaWork",
        .client_version = "test",
        .timeout_ms = 100,
        .configuration_fingerprint = [_]u8{3} ** 32,
    }});
    defer rejected.deinit();
    fake_core.forceNextMcpApplyDisposition(wire.MCP_APPLY_REJECTED);
    try std.testing.expectEqual(
        lifecycle.McpConfigurationApplyOutcome.rejected,
        try runtime.applyMcpConfiguration(&rejected),
    );
    try std.testing.expect(rejected.servers == null);
    try std.testing.expectEqual(@as(usize, 1), rejected_transport.deinits);
    try std.testing.expectEqual(@as(usize, 0), second_transport.deinits);
}

test "MCP refresh failure immediately invalidates the previous selection generation" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const projection = try runtime.refreshMcpCatalog();
    defer projection.deinit();
    const selection = try runtime.createMcpSelection(projection, &.{});
    defer selection.deinit();
    fake_core.forceNextMcpRefreshStatus(wire.STATUS_CORE_ERROR);
    try std.testing.expectError(error.McpRefreshFailed, runtime.refreshMcpCatalog());
    try std.testing.expectError(
        error.StaleMcpSelection,
        runtime.createMcpSelection(projection, &.{}),
    );
}

test "MCP typed refresh rejection retains the published generation without extending it" {
    for ([_]u32{ wire.STATUS_BUSY, wire.STATUS_OUT_OF_MEMORY, wire.STATUS_RESOURCE_LIMIT }) |status| {
        fake_core.reset();
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const projection = try runtime.refreshMcpCatalog();
        defer projection.deinit();
        fake_core.forceNextMcpRefreshStatus(status);
        try std.testing.expectError(error.McpRefreshRejected, runtime.refreshMcpCatalog());
        const retained = try runtime.createMcpSelection(projection, &.{});
        retained.deinit();
    }
}

test "MCP catalog refresh binds explicit Session selection and idle replacement" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const projection = try runtime.refreshMcpCatalog();
    defer projection.deinit();
    try std.testing.expectEqual(@as(u64, 7), projection.catalogGeneration());
    const selection = try runtime.createMcpSelection(projection, &.{});
    defer selection.deinit();
    const workspace_root = if (std.fs.path.sep == '\\')
        "C:\\tmp\\metawork-mcp-selection"
    else
        "/tmp/metawork-mcp-selection";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .{ .temporary = temporary_root },
        },
        .mcp_selection = selection,
    });
    try session.updateMcpSelection(null);
    fake_core.lock();
    const updates_after_clear = fake_core.mcp_updates;
    const selectors_after_clear = fake_core.last_mcp_update_selector_count;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), updates_after_clear);
    try std.testing.expectEqual(@as(?u64, 0), selectors_after_clear);
    try session.updateMcpSelection(selection);
    const queued_run = try session.prepareRun(.{ .text = "hold selection" });
    try std.testing.expectError(
        error.SessionNotIdle,
        session.updateMcpSelection(null),
    );
    try session.cancelPreparedRun(queued_run);
    fake_core.lock();
    const refreshes = fake_core.mcp_refreshes;
    const descriptions = fake_core.mcp_descriptions;
    const updates = fake_core.mcp_updates;
    const last_selector_count = fake_core.last_mcp_update_selector_count;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), refreshes);
    try std.testing.expectEqual(@as(usize, 1), descriptions);
    try std.testing.expectEqual(@as(usize, 2), updates);
    try std.testing.expectEqual(@as(?u64, 0), last_selector_count);
}

test "MCP selection mutation preserves reusable and poison status contracts" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const projection = try runtime.refreshMcpCatalog();
    defer projection.deinit();
    const selection = try runtime.createMcpSelection(projection, &.{});
    defer selection.deinit();
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = if (std.fs.path.sep == '\\') "C:\\tmp\\metawork-mcp-status" else "/tmp/metawork-mcp-status",
            .trust = .{ .temporary = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp" },
        },
        .mcp_selection = selection,
    });
    fake_core.forceNextMcpUpdateStatus(wire.STATUS_BUSY);
    try std.testing.expectError(error.SessionNotIdle, session.updateMcpSelection(null));
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    fake_core.forceNextMcpUpdateStatus(wire.STATUS_CHECKPOINT_BUDGET_REQUIRED);
    try std.testing.expectError(
        error.McpCheckpointBudgetRequired,
        session.updateMcpSelection(selection),
    );
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try session.updateMcpSelection(null);
    fake_core.lock();
    const cleared_selectors = fake_core.last_mcp_update_selector_count;
    fake_core.unlock();
    try std.testing.expectEqual(@as(?u64, 0), cleared_selectors);
    fake_core.forceNextMcpUpdateStatus(wire.STATUS_STALE_CATALOG);
    try std.testing.expectError(
        error.McpSelectionUpdateFailed,
        session.updateMcpSelection(selection),
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
}

const CompactThreadContext = struct {
    session: *lifecycle.Session,
    operation_id: u64,
    result: ?lifecycle.CompactTerminalResult = null,
};

fn compactOnThread(context: *CompactThreadContext) void {
    context.result = context.session.executePreparedCompact(
        context.operation_id,
    ) catch unreachable;
}

test "manual compact is a typed Session operation and preserves Run identity" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const operation_id = try session.prepareCompact();
    try std.testing.expectEqual(@as(u64, 1), operation_id);
    try std.testing.expectEqual(
        lifecycle.SessionState.compact_queued,
        session.snapshot().state,
    );
    try std.testing.expectError(
        error.SessionNotIdle,
        session.prepareRun(.{ .text = "must wait" }),
    );
    var terminal = try session.executePreparedCompact(operation_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?lifecycle.CompactOutcome, .compacted), terminal.outcome);
    try std.testing.expectEqual(@as(u64, 100), terminal.before_context_tokens);
    try std.testing.expectEqual(@as(u64, 40), terminal.after_context_tokens);
    try std.testing.expectEqual(@as(u64, 5), terminal.input_tokens);
    try std.testing.expectEqual(lifecycle.SessionDisposition.reusable, terminal.session_disposition_at_completion);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);

    const run_id = try submitSession(session, "continue after compact");
    try session.waitRun(run_id);
    var run_terminal = takeTestTerminal(session, run_id);
    defer run_terminal.deinit();
    try std.testing.expectEqual(@as(u64, 1), run_id);

    fake_core.forceNextCompactStatus(wire.STATUS_CHECKPOINT_BUDGET_REQUIRED);
    const budget_operation_id = try session.prepareCompact();
    var budget_terminal = try session.executePreparedCompact(budget_operation_id);
    defer budget_terminal.deinit();
    try std.testing.expectEqual(
        @as(?sdk.Status, .checkpoint_budget_required),
        budget_terminal.abi_status,
    );
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .abi_status),
        budget_terminal.failure,
    );
    try std.testing.expectEqual(
        lifecycle.SessionDisposition.reusable,
        budget_terminal.session_disposition_at_completion,
    );
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);

    const retry_run_id = try submitSession(session, "continue after compact budget rejection");
    try session.waitRun(retry_run_id);
    var retry_terminal = takeTestTerminal(session, retry_run_id);
    defer retry_terminal.deinit();
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), retry_terminal.stop_reason);
    try closeSession(session, .session_close);
}

test "manual compact cancellation waits for the typed aborted result" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const operation_id = try session.prepareCompact();
    var context = CompactThreadContext{
        .session = session,
        .operation_id = operation_id,
    };
    {
        const thread = try std.Thread.spawn(.{}, compactOnThread, .{&context});
        defer thread.join();
        defer fake_core.releaseControlled();
        // Host phase publication precedes the SDK call. This test exercises
        // aborting an entered compact, so synchronize on the fake Core fact.
        var entered = false;
        for (0..5000) |_| {
            fake_core.lock();
            entered = fake_core.compact_calls == 1;
            fake_core.unlock();
            if (entered) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(entered);
        try session.requestCompactCancellation(operation_id, .user_cancel);
    }
    var terminal = context.result.?;
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?lifecycle.CompactOutcome, .aborted), terminal.outcome);
    try std.testing.expectEqual(@as(?sdk.Status, .ok), terminal.abort_status);
    try std.testing.expectEqual(@as(?lifecycle.ExternalInterruption, .user_cancel), terminal.interruption);
    fake_core.lock();
    const abort_calls = fake_core.compact_abort_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), abort_calls);
    try closeSession(session, .session_close);
}

test "accepted compact cancellation requires the typed aborted result" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    fake_core.forceNextCompactAbortStatus(wire.STATUS_OK);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const operation_id = try session.prepareCompact();
    var context = CompactThreadContext{
        .session = session,
        .operation_id = operation_id,
    };
    const thread = try std.Thread.spawn(.{}, compactOnThread, .{&context});
    try session.waitForState(.compacting);
    try session.requestCompactCancellation(operation_id, .user_cancel);
    fake_core.releaseControlled();
    thread.join();
    var terminal = context.result.?;
    defer terminal.deinit();
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .dependency_contract),
        terminal.failure,
    );
    try std.testing.expectEqual(@as(?sdk.Status, .ok), terminal.abort_status);
    try std.testing.expectEqual(
        lifecycle.SessionDisposition.poisoned,
        terminal.session_disposition_at_completion,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "malformed compact result poisons Session and queued compact can be cancelled" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    inline for (.{ .size, .threshold, .transcript }) |field| {
        const session = try openSession(runtime);
        const cancelled_id = try session.prepareCompact();
        try session.cancelPreparedCompact(cancelled_id);
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
        fake_core.makeNextCompactResultMalformed(field);
        const operation_id = try session.prepareCompact();
        var terminal = try session.executePreparedCompact(operation_id);
        defer terminal.deinit();
        try std.testing.expectEqual(
            @as(?lifecycle.TerminalFailure, .dependency_contract),
            terminal.failure,
        );
        try std.testing.expectEqual(lifecycle.SessionDisposition.poisoned, terminal.session_disposition_at_completion);
        try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
        try closeSession(session, .session_close);
        try runtime.releaseClosedSession(session);
    }
}

test "Runtime rejects missing required ABI tables and entries" {
    var api = fake_api;
    api.skill = null;
    try std.testing.expectError(
        error.UnsupportedAbi,
        lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ),
    );

    var session_api = api.session.?.*;
    session_api.submit_input = null;
    api = fake_api;
    api.session = &session_api;
    try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &api,
        .{ .max_sessions = 1 },
    ));
    session_api = fake_api.session.?.*;
    session_api.update_credential = null;
    api = fake_api;
    api.session = &session_api;
    try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &api,
        .{ .max_sessions = 1 },
    ));
    inline for (.{ "goal", "team", "auth", "provider", "models", "agents", "transcript", "jobs", "kg", "teamwork" }) |field| {
        api = fake_api;
        @field(api, field) = null;
        try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ));
    }
    inline for (.{ "get", "set", "update", "clear" }) |field| {
        var table = fake_api.goal.?.*;
        @field(table, field) = null;
        api = fake_api;
        api.goal = &table;
        try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ));
    }
    inline for (.{ "describe", "poll" }) |field| {
        var table = fake_api.team.?.*;
        @field(table, field) = null;
        api = fake_api;
        api.team = &table;
        try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ));
    }
    inline for (.{
        .{ "session_control", .{ "set_reasoning_effort", "set_route", "set_additional_directories", "poll_events", "append_input" } },
        .{ "team", .{"take_spawn"} },
        .{ "mcp", .{"connect_configured"} },
        .{ "transcript", .{ "delete_session", "export_session" } },
        .{ "jobs", .{ "list_tasks", "stop_all" } },
    }) |group| {
        inline for (group[1]) |entry| {
            var table = @field(fake_api, group[0]).?.*;
            @field(table, entry) = null;
            api = fake_api;
            @field(api, group[0]) = &table;
            try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
                std.testing.io,
                std.testing.allocator,
                &api,
                .{ .max_sessions = 1 },
            ));
        }
    }
    session_api = fake_api.session.?.*;
    session_api.run_input = null;
    api = fake_api;
    api.session = &session_api;
    try std.testing.expectError(
        error.UnsupportedAbi,
        lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ),
    );

    var session_control_api = api.session_control.?.*;
    session_control_api.describe = null;
    api = fake_api;
    api.session_control = &session_control_api;
    try std.testing.expectError(
        error.UnsupportedAbi,
        lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ),
    );

    session_control_api = fake_api.session_control.?.*;
    session_control_api.set_prompt_profile = null;
    api = fake_api;
    api.session_control = &session_control_api;
    try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &api,
        .{ .max_sessions = 1 },
    ));
    session_control_api = fake_api.session_control.?.*;
    session_control_api.update_permission_mode = null;
    try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &api,
        .{ .max_sessions = 1 },
    ));
    session_control_api = fake_api.session_control.?.*;
    session_control_api.struct_size = 72;
    try std.testing.expectError(error.UnsupportedAbi, lifecycle.Runtime.initWithApi(
        std.testing.io,
        std.testing.allocator,
        &api,
        .{ .max_sessions = 1 },
    ));

    var mcp_api = api.mcp.?.*;
    mcp_api.apply_configuration = null;
    api = fake_api;
    api.mcp = &mcp_api;
    try std.testing.expectError(
        error.UnsupportedAbi,
        lifecycle.Runtime.initWithApi(
            std.testing.io,
            std.testing.allocator,
            &api,
            .{ .max_sessions = 1 },
        ),
    );
}

test "Catalog leases copy descriptors and block Runtime destroy until exactly-once release" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    var runtime_done = false;
    var lease: ?*lifecycle.CatalogLease = null;
    var projection: ?lifecycle.CatalogProjection = null;
    defer {
        if (projection) |*value| value.deinit();
        if (lease) |value| runtime.releaseSkillCatalog(value) catch {};
        if (!runtime_done) runtime.shutdown() catch {};
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);

    const acquisition = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "workspace-1" } },
    });
    lease = acquisition.lease;
    projection = acquisition.projection;
    try std.testing.expectEqualStrings(
        fixture.fixture_catalog_revision,
        projection.?.revision,
    );
    try std.testing.expectEqual(lifecycle.CatalogHealth.healthy, projection.?.health);
    try std.testing.expectEqual(@as(usize, 1), projection.?.skills.len);
    try std.testing.expectEqualStrings("review", projection.?.skills[0].invocation_name);
    try std.testing.expectEqualStrings("target", projection.?.skills[0].argument_names[0]);

    fake_core.lock();
    const queried = fake_core.catalog_queries;
    const released_before = fake_core.catalog_releases;
    const descriptor_releases = fake_core.buffer_releases;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), queried);
    try std.testing.expectEqual(@as(usize, 0), released_before);
    try std.testing.expectEqual(@as(usize, 1), descriptor_releases);
    try std.testing.expectError(
        error.CatalogLeasesOutstanding,
        runtime.shutdown(),
    );

    projection.?.deinit();
    projection = null;
    try runtime.releaseSkillCatalog(lease.?);
    lease = null;
    fake_core.lock();
    const released_after = fake_core.catalog_releases;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), released_after);
    try runtime.shutdown();
    runtime_done = true;
}

test "canonical AgentCore resolves additional Skill sources conflicts and Workspace precedence" {
    var source: CatalogSourceTracker = .{};
    defer std.testing.expectEqual(@as(usize, 1), source.references.load(.acquire)) catch unreachable;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "home", "workspace", "source-a/review", "source-b/review" }) |dir|
        try tmp.dir.createDirPath(std.testing.io, dir);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "source-a/review/SKILL.md",
        .data = "---\nname: Review A\ndescription: Review from source A\n---\nInspect the requested file.\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "source-b/review/SKILL.md",
        .data = "---\nname: Review B\ndescription: Review from source B\n---\nInspect the requested change.\n",
    });
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const source_a = try tmp.dir.realPathFileAlloc(std.testing.io, "source-a", std.testing.allocator);
    defer std.testing.allocator.free(source_a);
    const source_b = try tmp.dir.realPathFileAlloc(std.testing.io, "source-b", std.testing.allocator);
    defer std.testing.allocator.free(source_b);
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var sources = [_]lifecycle.CatalogSource{
        .{ .canonical_root = source_a, .scope = .user, .source_instance_id = "compat.a" },
        .{ .canonical_root = source_b, .scope = .user, .source_instance_id = "compat.b" },
    };
    var query: lifecycle.CatalogQuery = .{
        .canonical_user_home = home,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "sources" } },
        .additional_sources = sources[0..1],
        .source_lifetime = source.lifetime(),
    };
    var first = try runtime.querySkillCatalog(query);
    defer first.projection.deinit();
    defer runtime.releaseSkillCatalog(first.lease) catch unreachable;
    try std.testing.expectEqual(@as(usize, 1), first.projection.skills.len);
    try std.testing.expectEqualStrings("compat.a", first.projection.skills[0].source_instance_id);
    try std.testing.expectEqualStrings("Review A", first.projection.skills[0].display_name);
    query.additional_sources = &sources;
    var conflict = try runtime.querySkillCatalog(query);
    defer conflict.projection.deinit();
    // The projection remains valid after the Core lease is released.
    try runtime.releaseSkillCatalog(conflict.lease);
    try std.testing.expectEqual(lifecycle.CatalogHealth.degraded, conflict.projection.health);
    try std.testing.expectEqual(@as(usize, 0), conflict.projection.skills.len);
    try std.testing.expectEqual(@as(usize, 1), conflict.projection.issues.len);
    try std.testing.expectEqual(lifecycle.CatalogIssueCode.source_conflict, conflict.projection.issues[0].code);
    try std.testing.expectEqualStrings("review", conflict.projection.issues[0].skill_policy_key.?);
    std.mem.swap(lifecycle.CatalogSource, &sources[0], &sources[1]);
    var reversed = try runtime.querySkillCatalog(query);
    defer reversed.projection.deinit();
    try runtime.releaseSkillCatalog(reversed.lease);
    try std.testing.expectEqualStrings(conflict.projection.revision, reversed.projection.revision);
    sources[0].scope = .workspace;
    var winner = try runtime.querySkillCatalog(query);
    defer winner.projection.deinit();
    defer runtime.releaseSkillCatalog(winner.lease) catch unreachable;
    try std.testing.expectEqual(@as(usize, 1), winner.projection.skills.len);
    try std.testing.expectEqualStrings("compat.b", winner.projection.skills[0].source_instance_id);
    try std.testing.expectEqual(lifecycle.CatalogSourceScope.workspace, winner.projection.skills[0].source_scope);
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = home,
        .workspace_epoch = "sources",
        .skill_catalog = first.lease,
        .skill_policy = .{ .granted_skill_ids = &.{first.projection.skills[0].skill_id} },
    });
    defer session.close(.session_close) catch unreachable;
    try session.refreshSkillCatalog(winner.lease, .{ .granted_skill_ids = &.{winner.projection.skills[0].skill_id} });
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
}

test "captured Skill restore inputs retain the exact lease policy and Runtime shutdown fence" {
    fake_core.reset();
    var source: CatalogSourceTracker = .{};
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var acquisition = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "restore-inputs" } },
        .source_lifetime = source.lifetime(),
    });
    try std.testing.expectEqual(@as(usize, 2), source.references.load(.acquire));
    const expected = try std.testing.allocator.dupe(u8, acquisition.projection.skills[0].skill_id);
    defer std.testing.allocator.free(expected);
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "restore-inputs",
        .skill_catalog = acquisition.lease,
        .skill_policy = .{ .granted_skill_ids = &.{acquisition.projection.skills[0].skill_id} },
    });
    var captured = try session.captureRestoreInputs();
    try std.testing.expectEqual(lifecycle.PermissionMode.default, captured.permission_mode);
    try std.testing.expectEqual(lifecycle.ShellPolicy.unrestricted, captured.shell_policy);
    try runtime.releaseSkillCatalog(acquisition.lease);
    acquisition.projection.deinit();
    try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_releases);
    try session.close(.session_close);
    try runtime.releaseClosedSession(session);
    const restored = captured.skill.?.borrow();
    try std.testing.expectEqual(@as(usize, 1), restored.policy.granted_skill_ids.len);
    try std.testing.expectEqualStrings(expected, restored.policy.granted_skill_ids[0]);
    try std.testing.expectError(error.CatalogLeasesOutstanding, runtime.shutdown());
    try std.testing.expectEqual(@as(usize, 2), source.references.load(.acquire));
    try captured.deinit();
    try std.testing.expectEqual(@as(usize, 1), source.references.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake_core.catalog_releases);
    try runtime.shutdown();
}

test "catalog source pin refusal rolls back acquisition and a consumed Core release error unpins once" {
    fake_core.reset();
    var source: CatalogSourceTracker = .{ .deny = true };
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const query: lifecycle.CatalogQuery = .{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "source-pin" } },
        .source_lifetime = source.lifetime(),
    };
    try std.testing.expectError(error.CatalogResourceLimit, runtime.querySkillCatalog(query));
    try std.testing.expectEqual(@as(usize, 1), source.references.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), fake_core.catalog_releases);
    source.deny = false;
    var acquired = try runtime.querySkillCatalog(query);
    defer acquired.projection.deinit();
    try std.testing.expectEqual(@as(usize, 2), source.references.load(.acquire));
    fake_core.catalog_release_failures = 1;
    try std.testing.expectError(error.CatalogReleaseFailed, runtime.releaseSkillCatalog(acquired.lease));
    try std.testing.expectEqual(@as(usize, 1), source.references.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), fake_core.catalog_releases);
    try runtime.shutdown();
}

test "final Skill restore reference release failure retains the closing Session for retry" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var acquisition = try runtime.querySkillCatalog(.{ .canonical_user_home = root, .target = .{ .workspace = .{ .canonical_root = root, .epoch = "release-failure" } } });
    defer acquisition.projection.deinit();
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "release-failure",
        .skill_catalog = acquisition.lease,
        .skill_policy = .{},
    });
    try runtime.releaseSkillCatalog(acquisition.lease);
    fake_core.catalog_release_failures = 1;
    const destroyed = fake_core.session_destroyed;
    try std.testing.expectError(error.CatalogReleaseFailed, session.close(.session_close));
    try std.testing.expectEqual(lifecycle.SessionState.closing, session.snapshot().state);
    try std.testing.expectEqual(destroyed, fake_core.session_destroyed);
    try std.testing.expectEqual(@as(usize, 1), fake_core.catalog_releases);
    try session.close(.session_close);
    try std.testing.expectEqual(destroyed + 1, fake_core.session_destroyed);
    try std.testing.expectEqual(@as(usize, 1), fake_core.catalog_releases);
    try runtime.releaseClosedSession(session);
}

test "Skill restore capture allocation failures preserve Session authority and lease ownership" {
    fake_core.reset();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const runtime = try lifecycle.Runtime.initWithApi(std.testing.io, failing.allocator(), &fake_api, .{
        .max_sessions = 1,
    });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var acquisition = try runtime.querySkillCatalog(.{ .canonical_user_home = root, .target = .{ .workspace = .{ .canonical_root = root, .epoch = "capture-allocation" } } });
    defer acquisition.projection.deinit();
    defer runtime.releaseSkillCatalog(acquisition.lease) catch unreachable;
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "capture-allocation",
        .skill_catalog = acquisition.lease,
        .skill_policy = .{ .granted_skill_ids = &.{acquisition.projection.skills[0].skill_id} },
    });
    defer session.close(.session_close) catch unreachable;
    for (0..256) |offset| {
        failing.fail_index = failing.alloc_index + offset;
        failing.has_induced_failure = false;
        var captured = session.captureRestoreInputs() catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            try std.testing.expect(err == error.OutOfMemory or err == error.PermissionModeUpdateFailed);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
            try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_releases);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(offset != 0);
        try std.testing.expectEqualStrings(acquisition.projection.skills[0].skill_id, captured.skill.?.borrow().policy.granted_skill_ids[0]);
        try captured.deinit();
        return;
    }
    return error.TestUnexpectedResult;
}

test "Catalog additional sources are encoded exactly and borrowed only for the query" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var expected_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &expected_hash, .{});
    var source_id = "compat.source".*;
    const source = lifecycle.CatalogSource{
        .canonical_root = root,
        .scope = .user,
        .source_instance_id = &source_id,
    };
    var sources: [wire.MAX_SKILL_SOURCES_V1 + 1]lifecycle.CatalogSource = @splat(source);
    sources[0].scope = .workspace;
    for (&sources, 0..) |*entry, index| entry.priority = -@as(i32, @intCast(index)) - 1;
    for ([_]usize{ 0, 1, 4, wire.MAX_SKILL_SOURCES_V1 }) |count| {
        var acquisition = try runtime.querySkillCatalog(.{
            .canonical_user_home = root,
            .target = .{ .workspace = .{ .canonical_root = root, .epoch = "sources" } },
            .additional_sources = sources[0..count],
            .default_source_priority = 999,
        });
        defer acquisition.projection.deinit();
        try runtime.releaseSkillCatalog(acquisition.lease);
        try std.testing.expectEqual(count, fake_core.catalog_source_count);
        try std.testing.expectEqual(@as(i32, 999), fake_core.catalog_default_user_priority);
        try std.testing.expectEqual(@as(i32, 999), fake_core.catalog_default_workspace_priority);
        for (fake_core.catalog_sources[0..count], 0..) |seen, index| {
            try std.testing.expectEqual(if (index == 0) wire.SKILL_SOURCE_WORKSPACE else wire.SKILL_SOURCE_USER, seen.scope);
            try std.testing.expectEqual(sources[index].priority, seen.priority);
            try std.testing.expectEqualDeep(expected_hash, seen.root_hash);
            try std.testing.expectEqualStrings(&source_id, seen.id[0..seen.id_len]);
        }
        try std.testing.expectEqualStrings("review", acquisition.projection.skills[0].invocation_name);
    }
    @memset(&source_id, 'x');
    try std.testing.expectEqualStrings("compat.source", fake_core.catalog_sources[0].id[0..13]);
    try std.testing.expectError(error.CatalogResourceLimit, runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "" } },
        .additional_sources = &sources,
        .default_source_priority = 999,
    }));
    try std.testing.expectEqual(@as(usize, 4), fake_core.catalog_queries);
}

test "Management catalog preserves source priorities in the shared default scope" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var sources: [4]lifecycle.CatalogSource = @splat(.{
        .canonical_root = root,
        .scope = .user,
        .source_instance_id = "personal",
    });
    for (&sources, 0..) |*entry, index| entry.priority = -@as(i32, @intCast(index)) - 1;
    var acquisition = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .management,
        .additional_sources = &sources,
        .default_source_priority = 999,
    });
    defer acquisition.projection.deinit();
    defer runtime.releaseSkillCatalog(acquisition.lease) catch unreachable;
    try std.testing.expectEqual(@as(usize, 4), fake_core.catalog_source_count);
    try std.testing.expectEqual(@as(i32, 999), fake_core.catalog_default_user_priority);
    try std.testing.expectEqual(@as(i32, 999), fake_core.catalog_default_workspace_priority);
    for (fake_core.catalog_sources[0..4], sources) |seen, source| {
        try std.testing.expectEqual(wire.SKILL_SOURCE_WORKSPACE, seen.scope);
        try std.testing.expectEqual(source.priority, seen.priority);
    }
    for (sources) |source| try std.testing.expectEqual(lifecycle.CatalogSourceScope.user, source.scope);
}

test "canonical AgentCore management and Workspace resolve all personal and project source selections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dirs = [_][]const u8{
        "home/.claude/skills", "workspace/.claude/skills", "home/.codex/skills", "workspace/.codex/skills",
    };
    for (dirs ++ .{"home/.agents/skills"}) |dir| {
        const entry = try std.fs.path.join(std.testing.allocator, &.{ dir, "review" });
        defer std.testing.allocator.free(entry);
        try tmp.dir.createDirPath(std.testing.io, entry);
        const file = try std.fs.path.join(std.testing.allocator, &.{ entry, "SKILL.md" });
        defer std.testing.allocator.free(file);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "---\nname: Review\ndescription: Review this change\n---\nInspect the requested file.\n" });
    }
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var roots: [4][:0]u8 = undefined;
    var root_count: usize = 0;
    defer for (roots[0..root_count]) |path| std.testing.allocator.free(path);
    for (dirs, 0..) |dir, index| {
        roots[index] = try tmp.dir.realPathFileAlloc(std.testing.io, dir, std.testing.allocator);
        root_count += 1;
    }
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const ids = [_][]const u8{ "compat.claude.user", "compat.claude.workspace", "compat.codex.user", "compat.codex.workspace" };
    for (0..32) |variation| {
        const mask = variation % 16;
        var personal: [2]lifecycle.CatalogSource = undefined;
        var workspace: [4]lifecycle.CatalogSource = undefined;
        var personal_count: usize = 0;
        var workspace_count: usize = 0;
        var project_count: usize = 0;
        var project_id: []const u8 = "";
        for (roots, ids, 0..) |path, id, index| {
            if (mask & (@as(usize, 1) << @intCast(index)) == 0) continue;
            const source: lifecycle.CatalogSource = .{
                .canonical_root = path,
                .scope = if (index % 2 == 0) .user else .workspace,
                .source_instance_id = id,
            };
            workspace[workspace_count] = source;
            workspace_count += 1;
            if (source.scope == .user) {
                personal[personal_count] = source;
                personal_count += 1;
            } else {
                project_count += 1;
                project_id = id;
            }
        }
        if (variation >= 16) {
            std.mem.reverse(lifecycle.CatalogSource, personal[0..personal_count]);
            std.mem.reverse(lifecycle.CatalogSource, workspace[0..workspace_count]);
        }
        var management = try runtime.querySkillCatalog(.{
            .canonical_user_home = home,
            .target = .management,
            .additional_sources = personal[0..personal_count],
        });
        defer management.projection.deinit();
        defer runtime.releaseSkillCatalog(management.lease) catch unreachable;
        var effective = try runtime.querySkillCatalog(.{
            .canonical_user_home = home,
            .target = .{ .workspace = .{ .canonical_root = root, .epoch = "selection" } },
            .additional_sources = workspace[0..workspace_count],
        });
        defer effective.projection.deinit();
        defer runtime.releaseSkillCatalog(effective.lease) catch unreachable;
        try std.testing.expectEqual(@as(usize, if (personal_count == 0) 1 else 0), management.projection.skills.len);
        try std.testing.expectEqual(@as(usize, if (personal_count == 0) 0 else 1), management.projection.issues.len);
        if (personal_count != 0)
            try std.testing.expectEqual(lifecycle.CatalogIssueCode.source_conflict, management.projection.issues[0].code);
        const conflict = project_count > 1 or (project_count == 0 and personal_count != 0);
        try std.testing.expectEqual(@as(usize, if (conflict) 0 else 1), effective.projection.skills.len);
        try std.testing.expectEqual(@as(usize, if (conflict) 1 else 0), effective.projection.issues.len);
        if (conflict)
            try std.testing.expectEqual(lifecycle.CatalogIssueCode.source_conflict, effective.projection.issues[0].code)
        else
            try std.testing.expectEqualStrings(if (project_count == 1) project_id else "agents.user.default", effective.projection.skills[0].source_instance_id);
    }
    // A malformed higher-priority definition must not reveal a lower winner.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/.claude/skills/review/SKILL.md", .data = "\xff" });
    var broken = try runtime.querySkillCatalog(.{
        .canonical_user_home = home,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "broken" } },
        .additional_sources = &.{.{ .canonical_root = roots[1], .scope = .workspace, .source_instance_id = ids[1] }},
    });
    defer broken.projection.deinit();
    defer runtime.releaseSkillCatalog(broken.lease) catch unreachable;
    try std.testing.expectEqual(@as(usize, 0), broken.projection.skills.len);
    try std.testing.expectEqual(@as(usize, 1), broken.projection.issues.len);
    try std.testing.expectEqual(lifecycle.CatalogIssueCode.invalid_definition, broken.projection.issues[0].code);
    // Product deduplicates compatible roots when home equals Workspace. The
    // one retained rule's selected scope must still follow Core priority.
    for ([_]lifecycle.CatalogSourceScope{ .user, .workspace }) |scope| {
        var shared = try runtime.querySkillCatalog(.{
            .canonical_user_home = home,
            .target = .{ .workspace = .{ .canonical_root = home, .epoch = "shared" } },
            .additional_sources = &.{.{ .canonical_root = roots[0], .scope = scope, .source_instance_id = if (scope == .user) ids[0] else ids[1] }},
        });
        defer shared.projection.deinit();
        defer runtime.releaseSkillCatalog(shared.lease) catch unreachable;
        try std.testing.expectEqual(@as(usize, if (scope == .user) 1 else 0), shared.projection.skills.len);
        if (scope == .user)
            try std.testing.expectEqualStrings("agents.workspace.default", shared.projection.skills[0].source_instance_id)
        else
            try std.testing.expectEqual(lifecycle.CatalogIssueCode.source_conflict, shared.projection.issues[0].code);
    }
}

test "canonical AgentCore applies standard Skill root priorities and ignores retired sources across management Workspace and shared roots" {
    const sources = fixture.product_skill.sources;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dirs = [_][]const u8{
        "home/.agents/skills",      "home/.codex/skills",      "home/.claude/skills",      "builtin",
        "workspace/.agents/skills", "workspace/.codex/skills", "workspace/.claude/skills",
    };
    for (dirs) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    const cases = .{
        .{ "agents", 0b1111111, "agents.workspace.default", "agents.workspace.default", "agents.workspace.default" },
        .{ "builtin", 0b0001000, "metawork.builtin", "metawork.builtin", "metawork.builtin" },
        .{ "personal", 0b0001111, "agents.workspace.default", "agents.user.default", "agents.workspace.default" },
        .{ "retired-claude", 0b1000100, "", "", "" },
        .{ "retired-codex", 0b0100010, "", "", "" },
    };
    inline for (cases) |case| {
        for (dirs, 0..) |dir, index| {
            if (case[1] & (@as(usize, 1) << @intCast(index)) == 0) continue;
            const entry = try std.fs.path.join(std.testing.allocator, &.{ dir, case[0] });
            defer std.testing.allocator.free(entry);
            try tmp.dir.createDirPath(std.testing.io, entry);
            const file = try std.fs.path.join(std.testing.allocator, &.{ entry, "SKILL.md" });
            defer std.testing.allocator.free(file);
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file, .data = "---\nname: Review\ndescription: Review this change\n---\nInspect the requested file.\n" });
        }
    }
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const workspace = try tmp.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
    defer std.testing.allocator.free(workspace);
    const builtin_root = try tmp.dir.realPathFileAlloc(std.testing.io, "builtin", std.testing.allocator);
    defer std.testing.allocator.free(builtin_root);
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    for ([_]?[]const u8{ null, workspace, home }, 0..) |root, purpose| {
        var discovery = try sources.discover(std.testing.io, std.testing.allocator, home, root);
        defer discovery.deinit();
        try discovery.appendBuiltin(std.testing.io, builtin_root);
        var acquisition = try runtime.querySkillCatalog(.{
            .canonical_user_home = home,
            .target = if (root) |path| .{ .workspace = .{ .canonical_root = path, .epoch = "priority" } } else .management,
            .additional_sources = try discovery.additionalSources(),
            .default_source_priority = sources.default_source_priority,
        });
        defer acquisition.projection.deinit();
        defer runtime.releaseSkillCatalog(acquisition.lease) catch unreachable;
        try std.testing.expectEqual(lifecycle.CatalogHealth.healthy, acquisition.projection.health);
        try std.testing.expectEqual(cases.len - 2, acquisition.projection.skills.len);
        inline for (cases) |case| {
            var found = false;
            for (acquisition.projection.skills) |skill| {
                if (!std.mem.eql(u8, case[0], skill.invocation_name)) continue;
                const expected = switch (purpose) {
                    0 => case[2],
                    1 => case[3],
                    else => case[4],
                };
                try std.testing.expectEqualStrings(expected, skill.source_instance_id);
                found = true;
            }
            try std.testing.expectEqual(case[2].len != 0, found);
        }
    }
    // An invalid higher-ranked definition must not expose a lower source.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.agents/skills/personal/SKILL.md", .data = "\xff" });
    var discovery = try sources.discover(std.testing.io, std.testing.allocator, home, null);
    defer discovery.deinit();
    try discovery.appendBuiltin(std.testing.io, builtin_root);
    var broken = try runtime.querySkillCatalog(.{
        .canonical_user_home = home,
        .target = .management,
        .additional_sources = try discovery.additionalSources(),
        .default_source_priority = sources.default_source_priority,
    });
    defer broken.projection.deinit();
    defer runtime.releaseSkillCatalog(broken.lease) catch unreachable;
    try std.testing.expectEqual(lifecycle.CatalogHealth.degraded, broken.projection.health);
    try std.testing.expectEqual(cases.len - 3, broken.projection.skills.len);
    for (broken.projection.skills) |skill| try std.testing.expect(!std.mem.eql(u8, "personal", skill.invocation_name));
    try std.testing.expectEqual(@as(usize, 1), broken.projection.issues.len);
    try std.testing.expectEqual(lifecycle.CatalogIssueCode.invalid_definition, broken.projection.issues[0].code);
}

test "Catalog invalid sources fail before Core and management rejects project sources" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    for ([_]lifecycle.CatalogSource{
        .{ .canonical_root = "", .scope = .user, .source_instance_id = "source" },
        .{ .canonical_root = "relative", .scope = .user, .source_instance_id = "source" },
        .{ .canonical_root = root, .scope = .user, .source_instance_id = "" },
        .{ .canonical_root = root, .scope = .user, .source_instance_id = "bad\x00id" },
        .{ .canonical_root = root, .scope = .user, .source_instance_id = "\xff" },
    }) |source| {
        try std.testing.expectError(error.InvalidCatalogQuery, runtime.querySkillCatalog(.{
            .canonical_user_home = root,
            .target = .{ .workspace = .{ .canonical_root = root, .epoch = "" } },
            .additional_sources = &.{source},
        }));
    }
    try std.testing.expectError(error.InvalidCatalogQuery, runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .management,
        .additional_sources = &.{.{ .canonical_root = root, .scope = .workspace, .source_instance_id = "source" }},
    }));
    // This length alone exhausts the budget, before any bytes or files are read.
    const oversized = try std.testing.allocator.alloc(u8, wire.MAX_SESSION_METADATA_BYTES_V1 + 1);
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(error.CatalogResourceLimit, runtime.querySkillCatalog(.{
        .canonical_user_home = oversized,
        .target = .management,
    }));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(temp_root);
    const missing_root = try std.fs.path.join(std.testing.allocator, &.{ temp_root, "missing-source" });
    defer std.testing.allocator.free(missing_root);
    try std.testing.expectError(error.InvalidCatalogQuery, runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "" } },
        .additional_sources = &.{.{ .canonical_root = missing_root, .scope = .user, .source_instance_id = "missing" }},
    }));
    try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_queries);
}

test "Catalog additional source allocation failures release all owners and leave Runtime reusable" {
    fake_core.reset();
    var source: CatalogSourceTracker = .{};
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const runtime = try lifecycle.Runtime.initWithApi(std.testing.io, failing.allocator(), &fake_api, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const query: lifecycle.CatalogQuery = .{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "allocation-failures" } },
        .additional_sources = &.{.{ .canonical_root = root, .scope = .user, .source_instance_id = "source" }},
        .source_lifetime = source.lifetime(),
    };
    for (0..256) |offset| {
        failing.fail_index = failing.alloc_index + offset;
        failing.has_induced_failure = false;
        var acquisition = runtime.querySkillCatalog(query) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            // Existing canonical-directory validation maps filesystem allocation
            // failure to InvalidCatalogQuery; subsequent allocations retain OOM.
            try std.testing.expect(err == error.OutOfMemory or err == error.InvalidCatalogQuery);
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqual(fake_core.catalog_queries, fake_core.catalog_releases);
            try std.testing.expectEqual(fake_core.catalog_queries, fake_core.buffer_releases);
            try std.testing.expectEqual(@as(usize, 1), source.references.load(.acquire));
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        defer acquisition.projection.deinit();
        try runtime.releaseSkillCatalog(acquisition.lease);
        try std.testing.expectEqual(@as(usize, 1), source.references.load(.acquire));
        try std.testing.expect(offset > 0);
        try std.testing.expectEqual(fake_core.catalog_queries, fake_core.catalog_releases);
        try std.testing.expectEqual(fake_core.catalog_queries, fake_core.buffer_releases);
        return;
    }
    return error.TestUnexpectedResult;
}

test "Management catalog leases cannot bind create restore or idle refresh even with matching paths" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 2 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var management = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .management,
        .additional_sources = &.{.{ .canonical_root = root, .scope = .user, .source_instance_id = "personal" }},
    });
    defer management.projection.deinit();
    defer runtime.releaseSkillCatalog(management.lease) catch unreachable;
    var options: lifecycle.SessionOpenOptions = .{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = root,
        .workspace_epoch = "",
        .skill_catalog = management.lease,
        .skill_policy = .{},
    };
    try std.testing.expectError(error.CatalogBindingMismatch, runtime.createSessionRoute(options));
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    var restore = restoreOptions(source.source(), "000000000000000000000001", 0, 0);
    restore.session = options;
    try std.testing.expectError(error.CatalogBindingMismatch, runtime.restoreSessionRoute(restore));
    options.skill_catalog = null;
    options.skill_policy = null;
    const session = try runtime.createSession(options);
    defer session.close(.session_close) catch unreachable;
    try std.testing.expectError(error.CatalogBindingMismatch, session.refreshSkillCatalog(management.lease, .{}));
    try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
    try std.testing.expectEqual(@as(usize, 0), fake_core.checkpoint_restores);
    try std.testing.expectEqual(@as(usize, 0), fake_core.catalog_refreshes);
    // The same root and empty epoch are valid for an explicitly Workspace lease.
    var workspace = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "" } },
        .additional_sources = &.{.{ .canonical_root = root, .scope = .workspace, .source_instance_id = "source" }},
    });
    defer workspace.projection.deinit();
    defer runtime.releaseSkillCatalog(workspace.lease) catch unreachable;
    try session.refreshSkillCatalog(workspace.lease, .{});
    try std.testing.expectEqual(@as(usize, 1), fake_core.catalog_refreshes);
}

test "invalid and duplicate catalog descriptors release every AgentCore owner" {
    inline for (.{ fixture.CatalogPlan.malformed, fixture.CatalogPlan.duplicate_skill_id }) |plan| {
        fake_core.reset();
        fake_core.setCatalogPlan(plan);
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const root = try std.Io.Dir.cwd().realPathFileAlloc(
            std.testing.io,
            ".",
            std.testing.allocator,
        );
        defer std.testing.allocator.free(root);
        try std.testing.expectError(error.InvalidCatalogDescriptor, runtime.querySkillCatalog(.{
            .canonical_user_home = root,
            .target = .{ .workspace = .{ .canonical_root = root, .epoch = "workspace-1" } },
            .additional_sources = &.{.{ .canonical_root = root, .scope = .user, .source_instance_id = "source" }},
        }));
        fake_core.lock();
        const releases = fake_core.catalog_releases;
        const buffers = fake_core.buffer_releases;
        fake_core.unlock();
        try std.testing.expectEqual(@as(usize, 1), releases);
        try std.testing.expectEqual(@as(usize, 1), buffers);
    }
}

test "Skill input is deep-copied and encoded only for the typed Core call" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var acquisition = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "workspace-1" } },
    });
    defer acquisition.projection.deinit();
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = root,
            .trust = .explicitly_trusted,
        },
        .canonical_user_home = root,
        .workspace_epoch = "workspace-1",
        .skill_catalog = acquisition.lease,
        .skill_policy = .{ .granted_skill_ids = &.{fixture.fixture_skill_id} },
    });
    try runtime.releaseSkillCatalog(acquisition.lease);

    const skill_id = try std.testing.allocator.dupe(
        u8,
        fixture.fixture_skill_id,
    );
    defer std.testing.allocator.free(skill_id);
    const revision = try std.testing.allocator.dupe(
        u8,
        fixture.fixture_catalog_revision,
    );
    defer std.testing.allocator.free(revision);
    const target = try std.testing.allocator.dupe(u8, "src/main.zig");
    defer std.testing.allocator.free(target);
    const focus = try std.testing.allocator.dupe(u8, "correctness");
    defer std.testing.allocator.free(focus);
    const run_id = try session.prepareRun(.{ .skill = .{
        .skill_id = skill_id,
        .catalog_revision = revision,
        .argument_values = &.{ target, focus },
    } });
    @memset(skill_id, 'x');
    @memset(revision, 'x');
    @memset(target, 'x');
    @memset(focus, 'x');
    var run = try session.beginRun(run_id);
    var terminal = run.execute();
    defer terminal.deinit();
    run.deinit();
    try std.testing.expectEqual(lifecycle.Status.ok, terminal.abi_status.?);
    fake_core.lock();
    const saw_skill = fake_core.skill_run_seen;
    const input_matches = fake_core.skill_input_matches;
    const home_seen = fake_core.workspace_home_seen;
    const bound = fake_core.skill_session_bound;
    const policy_seen = fake_core.skill_policy_seen;
    const permission_rules_absent = fake_core.permission_rules_absent;
    fake_core.unlock();
    try std.testing.expect(saw_skill);
    try std.testing.expect(input_matches);
    try std.testing.expect(home_seen);
    try std.testing.expect(bound);
    try std.testing.expect(policy_seen);
    try std.testing.expect(!permission_rules_absent);
    try session.close(.session_close);
}

test "Skill rejection statuses leave the Session reusable" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    const cases = [_]struct {
        plan: Plan,
        status: lifecycle.Status,
    }{
        .{ .plan = .stale_catalog, .status = .stale_catalog },
        .{ .plan = .skill_not_found, .status = .skill_not_found },
        .{ .plan = .invalid_skill_arguments, .status = .invalid_skill_arguments },
        .{ .plan = .skill_policy_violation, .status = .skill_policy_violation },
        .{ .plan = .skill_unavailable, .status = .skill_unavailable },
    };
    for (cases) |case| {
        fake_core.setNextPlan(case.plan);
        var acquisition = try runtime.querySkillCatalog(.{
            .canonical_user_home = root,
            .target = .{ .workspace = .{ .canonical_root = root, .epoch = "workspace-1" } },
        });
        const session = try runtime.createSession(.{
            .task_id = test_task_id,
            .binding_epoch = test_binding_epoch,
            .model_binding = fixtureModelBinding(.anthropic_messages),
            .permission_mode = .default,
            .shell_policy = .disabled,
            .workspace = .{
                .canonical_root = root,
                .trust = .explicitly_trusted,
            },
            .canonical_user_home = root,
            .workspace_epoch = "workspace-1",
            .skill_catalog = acquisition.lease,
            .skill_policy = .{ .granted_skill_ids = &.{fixture.fixture_skill_id} },
        });
        try runtime.releaseSkillCatalog(acquisition.lease);
        acquisition.projection.deinit();
        const run_id = try session.prepareRun(.{ .skill = .{
            .skill_id = fixture.fixture_skill_id,
            .catalog_revision = fixture.fixture_catalog_revision,
            .argument_values = &.{ "src/main.zig", "correctness" },
        } });
        var run = try session.beginRun(run_id);
        var terminal = run.execute();
        run.deinit();
        try std.testing.expectEqual(case.status, terminal.abi_status.?);
        try std.testing.expectEqual(
            lifecycle.SessionDisposition.reusable,
            terminal.session_disposition_at_completion,
        );
        terminal.deinit();
        const retry = try session.prepareRun(.{ .text = "still reusable" });
        try session.cancelPreparedRun(retry);
        try session.close(.session_close);
        try runtime.releaseClosedSession(session);
    }
}

test "Session catalog refresh binds explicit selection only while idle and rejects another Workspace epoch" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const root = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        ".",
        std.testing.allocator,
    );
    defer std.testing.allocator.free(root);
    var current = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "workspace-1" } },
    });
    defer current.projection.deinit();
    defer runtime.releaseSkillCatalog(current.lease) catch unreachable;
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = root,
            .trust = .explicitly_trusted,
        },
        .canonical_user_home = root,
        .workspace_epoch = "workspace-1",
    });

    const queued = try session.prepareRun(.{ .text = "queued" });
    try std.testing.expectError(
        error.SessionNotIdle,
        session.refreshSkillCatalog(current.lease, .{ .granted_skill_ids = &.{} }),
    );
    try session.cancelPreparedRun(queued);
    try session.refreshSkillCatalog(current.lease, .{
        .granted_skill_ids = &.{fixture.fixture_skill_id},
    });

    var other = try runtime.querySkillCatalog(.{
        .canonical_user_home = root,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "workspace-2" } },
    });
    defer other.projection.deinit();
    defer runtime.releaseSkillCatalog(other.lease) catch unreachable;
    try std.testing.expectError(
        error.CatalogBindingMismatch,
        session.refreshSkillCatalog(other.lease, .{ .granted_skill_ids = &.{} }),
    );
    for ([_]u32{
        wire.STATUS_RESOURCE_LIMIT,
        wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
    }) |recoverable_status| {
        fake_core.forceNextSkillUpdateStatus(recoverable_status);
        try std.testing.expectError(
            error.CatalogRefreshFailed,
            session.refreshSkillCatalog(current.lease, .{ .granted_skill_ids = &.{} }),
        );
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
        const reusable = try session.prepareRun(.{ .text = "still reusable" });
        try session.cancelPreparedRun(reusable);
    }
    fake_core.forceNextSkillUpdateStatus(wire.STATUS_STALE_COMPACT);
    try std.testing.expectError(
        error.CatalogRefreshFailed,
        session.refreshSkillCatalog(current.lease, .{ .granted_skill_ids = &.{} }),
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try std.testing.expectError(
        error.SessionPoisoned,
        session.prepareRun(.{ .text = "must not continue" }),
    );
    fake_core.lock();
    const refreshes = fake_core.catalog_refreshes;
    const policy_seen = fake_core.skill_policy_seen;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), refreshes);
    try std.testing.expect(policy_seen);
    try session.close(.session_close);
}

const UiAnswerThenIdentityMismatch = struct {
    session: ?*lifecycle.Session = null,
    invoked: bool = false,
    failed: bool = false,
    mismatch_status: ?u32 = null,

    fn notify(context: ?*anyopaque) lifecycle.EventReadyNotification {
        const self: *UiAnswerThenIdentityMismatch = @ptrCast(@alignCast(context orelse
            return .unavailable));
        if (self.invoked) return .already_pending;
        const session = self.session orelse return .already_pending;
        const request_id = session.pendingUiRequest() orelse return .already_pending;
        self.invoked = true;
        const run_id = session.snapshot().active_run_id;
        session.respondPermission(
            run_id,
            request_id,
            .allow_once,
        ) catch {
            self.failed = true;
            return .unavailable;
        };
        self.mismatch_status = fake_core.invokeRunningIdentityMismatch();
        if (self.mismatch_status == null) self.failed = true;
        return .scheduled;
    }
};

test "RunControlLease remains safe after natural completion" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try session.prepareRun(.{
        .text = "complete before the retained lease is released",
    });
    var run = try session.beginRun(run_id);
    var lease = run.control().tryAcquireLease().?;
    var terminal = run.execute();
    defer terminal.deinit();
    run.deinit();

    try std.testing.expectEqual(
        lifecycle.TerminationRequestResult.already_terminal,
        lease.requestTermination(.{ .interrupted = .user_cancel }),
    );
    lease.deinit();
    try closeSession(session, .session_close);
}

test "RunControlLease rejects a stale generation after slot reuse" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);

    const first_id = try session.prepareRun(.{ .text = "first generation" });
    var first = try session.beginRun(first_id);
    var stale = first.control().tryAcquireLease().?;
    var first_terminal = first.execute();
    defer first_terminal.deinit();
    first.deinit();

    const second_id = try session.prepareRun(.{ .text = "second generation" });
    var second = try session.beginRun(second_id);
    try std.testing.expectEqual(
        lifecycle.TerminationRequestResult.stale_run,
        stale.requestTermination(.{ .interrupted = .user_cancel }),
    );
    stale.deinit();
    var second_terminal = second.execute();
    defer second_terminal.deinit();
    second.deinit();
    try closeSession(session, .session_close);
}

test "RunControlLease termination before execute avoids the Core call" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try session.prepareRun(.{
        .text = "cancel before entering Core",
    });
    var run = try session.beginRun(run_id);
    var lease = run.control().tryAcquireLease().?;
    try std.testing.expectEqual(
        lifecycle.TerminationRequestResult.requested,
        lease.requestTermination(.{ .interrupted = .user_cancel }),
    );
    lease.deinit();
    var terminal = run.execute();
    defer terminal.deinit();
    run.deinit();

    try std.testing.expectEqual(@as(?u32, null), terminal.raw_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .user_cancel },
        terminal.termination_signal.?,
    );
    fake_core.lock();
    const run_calls = fake_core.run_calls;
    const abort_calls = fake_core.abort_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), run_calls);
    try std.testing.expectEqual(@as(usize, 0), abort_calls);
    try closeSession(session, .session_close);
}

test "RunControlLease close disables acquisition and waits for quiescence" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try session.prepareRun(.{
        .text = "retain control across close",
    });
    var run = try session.beginRun(run_id);
    const control = run.control();
    var lease = control.tryAcquireLease().?;
    var terminal = run.execute();
    terminal.deinit();
    run.deinit();

    const close_thread = try std.Thread.spawn(.{}, closeOnThread, .{session});
    try session.waitForState(.closing);
    try std.testing.expect(control.tryAcquireLease() == null);
    fake_core.lock();
    const destroyed_while_leased = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), destroyed_while_leased);
    lease.deinit();
    close_thread.join();
    try std.testing.expectEqual(lifecycle.SessionState.closed, session.snapshot().state);
}

test "Agent Runtime creates and destroys an idle Session" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 2,
        .max_sessions = 2,
    });
    defer deinitTestComposition(runtime);
    const session = try openSession(runtime);
    try std.testing.expect(fake_core.credential_seen);
    try std.testing.expect(fake_core.image_tool_seen);
    try std.testing.expect(fake_core.product_allowlist_seen);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try closeSession(session, .session_close);
    try closeSession(session, .session_close);
    try shutdownTestComposition(runtime);
    try shutdownTestComposition(runtime);
    try std.testing.expectEqual(@as(usize, 1), fake_core.runtime_created);
    try std.testing.expectEqual(@as(usize, 1), fake_core.runtime_destroyed);
    try std.testing.expectEqual(@as(usize, 1), fake_core.session_destroyed);
}

test "Session creation maps the selected protocol to the Core adapter and protocol codes" {
    const workspace_root = if (std.fs.path.sep == '\\') "C:\\tmp\\metawork-protocol" else "/tmp/metawork-protocol";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    for (session_protocol_cases) |case| {
        fake_core.reset();
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        var provider_id = "service-instance-a".*;
        const session = try runtime.createSession(.{
            .task_id = test_task_id,
            .binding_epoch = test_binding_epoch,
            .model_binding = .{
                .target = .{
                    .provider_id = &provider_id,
                    .protocol = case.protocol,
                    .base_url = "",
                    .model = "fixture-model",
                },
                .credential = "fixture-secret",
            },
            .permission_mode = .default,
            .shell_policy = .disabled,
            .workspace = .{
                .canonical_root = workspace_root,
                .trust = .{ .temporary = temporary_root },
            },
        });
        @memset(&provider_id, 'x');
        try std.testing.expectEqualStrings("service-instance-a", session.provider_id);
        try std.testing.expectEqual(case.protocol, session.protocol);
        try std.testing.expectEqual(@as(?u32, case.provider_code), fake_core.last_created_provider_kind_code);
        try std.testing.expectEqual(@as(?u32, case.protocol_code), fake_core.last_created_protocol_kind_code);
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
        try session.close(.session_close);
        try runtime.releaseClosedSession(session);
    }
}

test "model binding limits reject before Session and checkpoint Core calls" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 2 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const workspace_root = if (std.fs.path.sep == '\\')
        "C:\\tmp\\metawork-model-binding-limits"
    else
        "/tmp/metawork-model-binding-limits";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";

    var oversized_credential = [_]u8{0xff} ** 4097;
    var invalid_binding = fixtureModelBinding(.anthropic_messages);
    invalid_binding.credential = &oversized_credential;
    try std.testing.expectError(error.CoreCallFailed, runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = invalid_binding,
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .{ .temporary = temporary_root },
        },
    }));
    try std.testing.expectEqual(@as(usize, 0), fake_core.session_created);

    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    var oversized_model = [_]u8{'m'} ** 257;
    var restore_options = restoreOptions(
        source.source(),
        "000000000000000000000001",
        0,
        0,
    );
    restore_options.session.model_binding.target.model = &oversized_model;
    restore_options.expectation.model = &oversized_model;
    try std.testing.expectError(
        error.CoreCallFailed,
        runtime.restoreSessionRoute(restore_options),
    );
    try std.testing.expectEqual(@as(usize, 0), fake_core.checkpoint_restores);

    const session = try openSession(runtime);
    defer {
        closeSession(session, .session_close) catch unreachable;
        runtime.releaseClosedSession(session) catch unreachable;
    }
    try std.testing.expectError(error.CoreCallFailed, session.setModel(&oversized_model));
    var collector = CheckpointCollector{};
    try std.testing.expectError(error.InvalidLimits, session.exportCheckpoint(
        checkpoint_test_limits,
        collector.sink(),
        0,
        0,
        &oversized_model,
    ));
    try std.testing.expectEqual(@as(usize, 0), fake_core.checkpoint_exports);
}

test "Agent Runtime applies the fixed MetaWork built-in and Host tool surface to Session" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_storage);
    const workspace_root = root_storage[0..root_len];
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .{ .temporary = workspace_root },
        },
        .canonical_user_home = workspace_root,
        .workspace_epoch = "metawork-agent-tools",
    });
    defer closeSession(session, .session_close) catch {};

    const expected = [_][]const u8{
        "Read", "Write", "Edit", "Glob", "Grep", "Bash", "BashOutput", "KillShell", "WebSearch", "WebFetch", "GenerateImage", "PresentFiles", "ManageMcp", "GenerateVideo", "ViewImage", "ReadOffice", "LoadPythonRuntime", "ManageScheduledTasks", "ManageMemory", "GenerateAudio", "SearchKnowledge", "SeparateTask",
    };
    try std.testing.expectEqual(expected.len, fake_core.last_allowed_tool_count);
    for (expected, 0..) |name, index| {
        try std.testing.expectEqualStrings(
            name,
            fake_core.last_allowed_tool_names[index][0..name.len],
        );
    }
    for (fake_core.last_allowed_tool_names[0..fake_core.last_allowed_tool_count]) |storage|
        try std.testing.expect(std.mem.indexOf(u8, &storage, "AskUserQuestion") == null);
}

test "Workspace requires an absolute temporary or explicit trusted root" {
    fake_core.reset();
    const outside_temporary = if (std.fs.path.sep == '\\') "C:\\var\\not-temp" else "/var/not-temp";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    const non_canonical = if (std.fs.path.sep == '\\') "C:\\tmp\\..\\etc" else "/tmp/../etc";
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    try std.testing.expectError(error.InvalidWorkspace, runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{ .canonical_root = "relative", .trust = .explicitly_trusted },
    }));
    try std.testing.expectError(error.WorkspaceNotTrusted, runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = outside_temporary,
            .trust = .{ .temporary = temporary_root },
        },
    }));
    try std.testing.expectError(error.InvalidWorkspace, runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = non_canonical,
            .trust = .{ .temporary = temporary_root },
        },
    }));
}

test "queued prompt memory is bounded before allocation" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .max_prompt_bytes = 4,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    try std.testing.expectError(error.RunInputTooLarge, submitSession(session, "12345"));
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "pre-admission resource limit leaves the Session reusable" {
    fake_core.reset();
    fake_core.setNextPlan(.resource_limit);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const first_run = try submitSession(session, "exceed a Core resource limit");
    try session.waitRun(first_run);
    var first_terminal = takeTestTerminal(session, first_run);
    defer first_terminal.deinit();
    const first = session.snapshot();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_RESOURCE_LIMIT), first_terminal.raw_status_code);
    try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, .abi_status), first_terminal.failure);
    try std.testing.expectEqual(lifecycle.SessionDisposition.reusable, first_terminal.session_disposition_at_completion);
    // The fake Core returns one byte that is not UTF-8.
    try std.testing.expectEqualStrings("\u{FFFD}", first_terminal.diagnostic());
    try std.testing.expect(!first_terminal.diagnostic_truncated);
    try std.testing.expectEqual(lifecycle.SessionState.idle, first.state);

    const second_run = try submitSession(session, "the Session remains admitted");
    try session.waitRun(second_run);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "closing an active Run aborts, joins, and preserves the first termination signal" {
    try expectTerminationRace(.before_core);
    try expectTerminationRace(.in_core);
}

fn expectTerminationRace(when: enum { before_core, in_core }) !void {
    fake_core.reset();
    fake_core.setNextPlan(.controlled_callback_failed);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    // Session.running precedes Core admission. Exercise both sides of the
    // handoff, keeping the race between the two termination signals.
    const prompt = "race cancel with callback failure";
    const run_id = switch (when) {
        .before_core => try session.prepareRun(.{ .text = prompt }),
        .in_core => try submitSession(session, prompt),
    };
    var pending = if (when == .before_core) try session.beginRun(run_id) else null;
    if (when == .in_core) fake_core.waitRunEntered();

    const cancel_thread = try std.Thread.spawn(.{}, cancelOnThread, .{ session, run_id });
    const failure_thread = try std.Thread.spawn(.{}, failPipelineOnThread, .{session});
    cancel_thread.join();
    failure_thread.join();

    var terminal = if (pending) |*run| result: {
        defer run.deinit();
        break :result run.execute();
    } else result: {
        try session.waitRun(run_id);
        break :result takeTestTerminal(session, run_id);
    };
    defer terminal.deinit();
    const signal = terminal.termination_signal.?;
    try std.testing.expect(switch (signal) {
        .interrupted => |value| value == .user_cancel,
        .event_pump_failure => |value| value == .consumer_rejected,
        else => false,
    });
    session.recordTerminationSignal(.{ .interrupted = .timeout });
    try closeSession(session, .session_close);
    fake_core.lock();
    const run_calls = fake_core.run_calls;
    const abort_calls = fake_core.abort_calls;
    fake_core.unlock();

    try std.testing.expectEqual(when == .in_core, terminal.coreWasInvoked());
    if (when == .in_core) {
        try std.testing.expectEqual(@as(usize, 1), run_calls);
        try std.testing.expectEqual(@as(usize, 1), abort_calls);
        try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
    } else {
        try std.testing.expectEqual(.prevented_core_call, terminal.terminationEffect());
        try std.testing.expectEqual(@as(usize, 0), run_calls);
        try std.testing.expectEqual(@as(usize, 0), abort_calls);
    }
}

test "malformed Core events fail the Run instead of entering the bounded sink" {
    fake_core.reset();
    fake_core.setNextPlan(.malformed_event_callback);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "emit malformed event");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    const snapshot = session.snapshot();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .event_pump_failure = .invalid_event },
        terminal.termination_signal.?,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, snapshot.state);
    try std.testing.expectError(error.SessionPoisoned, submitSession(session, "must not continue"));
    try std.testing.expect(runtime.takeEvent() == null);
    try closeSession(session, .session_close);
    fake_core.lock();
    const releases = fake_core.buffer_releases;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), releases);
}

test "callback rejection facts survive tiny diagnostic capacity without changing failure semantics" {
    for ([_]usize{ 1, 512 }) |capacity| {
        fake_core.reset();
        fake_core.setNextPlan(.malformed_event_callback);
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1, .max_terminal_diagnostic_bytes = capacity });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const id = try session.prepareRun(.{ .text = "synthetic private text must not enter rejection facts" });
        var run = try session.beginRun(id);
        var terminal = run.execute();
        run.deinit();
        defer terminal.deinit();
        const rejection = terminal.first_callback_rejection orelse return error.ExpectedRejection;
        try std.testing.expectEqual(lifecycle.CallbackRejection.Boundary.event_decode, rejection.boundary);
        try std.testing.expectEqual(lifecycle.CallbackRejection.Reason.decode_failed, rejection.reason);
        try std.testing.expectEqual(id, rejection.host_run_id);
        try std.testing.expectEqual(@as(?usize, 2), rejection.encoded_bytes);
        try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
        try std.testing.expectEqual(lifecycle.TerminationSignal{ .event_pump_failure = .invalid_event }, terminal.termination_signal.?);
        try std.testing.expectEqual(lifecycle.SessionDisposition.poisoned, terminal.session_disposition_at_completion);
        try std.testing.expect(runtime.takeEvent() == null);
        try session.close(.session_close);
    }
}

test "oversized file changes degrade without terminating the Run" {
    fake_core.reset();
    fake_core.setNextPlan(.file_changes_callback);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .max_event_bytes = 256,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "drop oversized supplemental changes");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), terminal.stop_reason);
    try std.testing.expect(terminal.termination_signal == null);
    try std.testing.expect(terminal.file_changes_lost);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    var terminal_event = runtime.takeEvent().?;
    terminal_event.deinit();
    try std.testing.expect(runtime.takeEvent() == null);

    fake_core.setSessionPlan(.event_callback);
    const next_run_id = try submitSession(session, "loss state is per Run");
    try session.waitRun(next_run_id);
    var next_terminal = takeTestTerminal(session, next_run_id);
    defer next_terminal.deinit();
    try std.testing.expect(!next_terminal.file_changes_lost);
    var retained = runtime.takeEvent() orelse return error.ExpectedOwnedEvent;
    retained.deinit();
    try closeSession(session, .session_close);
}

test "oversized non-file event remains fatal" {
    fake_core.reset();
    fake_core.setNextPlan(.event_callback);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .max_event_bytes = 8,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "oversized control remains fatal");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .event_pump_failure = .event_too_large },
        terminal.termination_signal.?,
    );
    try std.testing.expect(!terminal.file_changes_lost);
    try closeSession(session, .session_close);
}

test "a Core event with an id that is not UTF-8 fails the Run before entering the bounded sink" {
    fake_core.reset();
    fake_core.setNextPlan(.invalid_utf8_event_callback);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "emit non-UTF-8 event");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    const snapshot = session.snapshot();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .event_pump_failure = .invalid_event },
        terminal.termination_signal.?,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, snapshot.state);
    try std.testing.expect(runtime.takeEvent() == null);
    try closeSession(session, .session_close);
}

test "RunContext identity violations fail closed and poison the Session" {
    fake_core.reset();
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 4,
        .event_capacity = 8,
        .per_session_event_capacity = 2,
        .control_reserved_capacity = 0,
        .per_session_control_reserved_capacity = 0,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    const plans = [_]Plan{
        .wrong_event_session_handle,
        .wrong_event_run_id,
        .same_run_session_id_mismatch,
        .concurrent_session_id_mismatch,
    };
    for (plans) |plan| {
        fake_core.setNextPlan(plan);
        const session = try openSession(runtime);
        const run_id = try submitSession(session, "reject invalid callback identity");
        try session.waitRun(run_id);
        var terminal = takeTestTerminal(session, run_id);
        defer terminal.deinit();
        try std.testing.expectEqual(
            @as(?u32, wire.STATUS_CALLBACK_FAILED),
            terminal.raw_status_code,
        );
        try std.testing.expectEqual(
            @as(?lifecycle.TerminalFailure, .dependency_contract),
            terminal.failure,
        );
        try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
        const rejection = terminal.first_callback_rejection orelse return error.ExpectedRejection;
        try std.testing.expectEqual(lifecycle.CallbackRejection.Boundary.admission, rejection.boundary);
        try std.testing.expectEqual(lifecycle.CallbackRejection.Reason.identity_mismatch, rejection.reason);
        try std.testing.expectEqual(run_id, rejection.host_run_id);
        if (plan == .wrong_event_run_id)
            try std.testing.expectEqual(@as(?u64, run_id + 1), rejection.observed_run_id);
        if (plan == .wrong_event_session_handle)
            try std.testing.expectEqual(@as(?bool, false), rejection.session_handle_matches);
        try std.testing.expectError(
            error.SessionPoisoned,
            submitSession(session, "identity failure is permanent"),
        );
        try closeSession(session, .session_close);
    }
    while (runtime.takeEvent()) |event| {
        var owned = event;
        owned.deinit();
    }
}

test "RunContext session identity remains stable across Runs" {
    fake_core.reset();
    fake_core.setNextPlan(.cross_run_session_id_mismatch);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_capacity = 2,
        .per_session_event_capacity = 2,
        .control_reserved_capacity = 0,
        .per_session_control_reserved_capacity = 0,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);

    const first_run = try submitSession(session, "bind Core session identity");
    try session.waitRun(first_run);
    var first_terminal = takeTestTerminal(session, first_run);
    defer first_terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), first_terminal.raw_status_code);
    var first_event = runtime.takeEvent().?;
    first_event.deinit();

    const second_run = try submitSession(session, "reject changed Core session identity");
    try session.waitRun(second_run);
    var second_terminal = takeTestTerminal(session, second_run);
    defer second_terminal.deinit();
    try std.testing.expectEqual(
        @as(?u32, wire.STATUS_CALLBACK_FAILED),
        second_terminal.raw_status_code,
    );
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .dependency_contract),
        second_terminal.failure,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "valid unknown observations are ignored without consuming pump capacity" {
    fake_core.reset();
    fake_core.setNextPlan(.unknown_event_callback);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_capacity = 1,
        .per_session_event_capacity = 1,
        .control_reserved_capacity = 0,
        .per_session_control_reserved_capacity = 0,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "emit a future observation");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    const snapshot = session.snapshot();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), terminal.stop_reason);
    try std.testing.expectEqual(lifecycle.SessionState.idle, snapshot.state);
    var terminal_event = runtime.takeEvent().?;
    defer terminal_event.deinit();
    try std.testing.expectEqual(lifecycle.CoreEventKind.run_state, std.meta.activeTag(terminal_event.event.value.known));
    try std.testing.expect(runtime.takeEvent() == null);
    try closeSession(session, .session_close);
}

test "a notification and a kind nobody knows leave the Session usable and log only what kind it was" {
    const log = @import("metawork_log_contract");
    for ([_]struct { fixture.Plan, []const u8, bool, []const u8 }{
        .{ .notification_callback, "notification", true, "{\"notification\":{\"message\":\"again\"}}" },
        .{ .unknown_event_callback, "future_observation", false, "{\"future_observation\":{\"answer\":43}}" },
    }) |case| {
        fake_core.reset();
        var records: log.testing.Records = .{ .only = .@"agent.observation_dropped" };
        const runtime = try createTestRuntime(.{ .max_sessions = 1, .log_sink = records.sink() });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        // Twice in a Run, then once more with no Run at all.
        fake_core.setSessionPlan(case[0]);
        for (0..2) |_| {
            const id = try session.prepareRun(.{ .text = "go on" });
            var run = try session.beginRun(id);
            defer run.deinit();
            var result = run.execute();
            defer result.deinit();
            try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), result.raw_status_code);
            try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
            while (runtime.takeEvent()) |event| {
                var owned = event;
                defer owned.deinit();
                try std.testing.expect(std.mem.indexOf(u8, owned.json, case[1]) == null);
            }
        }
        try std.testing.expectEqual(wire.EVENT_CONTINUE, lifecycle.Session.onEvent(session, null, sdk.bytesView(case[3])));
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
        // Once in a Session, and nothing it said.
        try std.testing.expectEqual(@as(usize, 1), records.count);
        try records.expect(0, .@"agent.observation_dropped", .info, .{ .origin = "external_service", .kind = case[1], .recognized = case[2] });
        try closeSession(session, .session_close);
    }
}

test "typed Core events are deep-copied into a bounded routed sink" {
    fake_core.reset();
    fake_core.setNextPlan(.event_callback);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_capacity = 4,
        .per_session_event_capacity = 4,
        .control_reserved_capacity = 0,
        .per_session_control_reserved_capacity = 0,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const first_run = try submitSession(session, "emit typed event");
    try session.waitRun(first_run);
    var first_terminal = takeTestTerminal(session, first_run);
    defer first_terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), first_terminal.raw_status_code);
    try std.testing.expectEqual(@as(?u32, wire.STOP_END_TURN), first_terminal.raw_stop_reason_code);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), first_terminal.stop_reason);

    const second_run = try submitSession(session, "preserve FIFO order");
    try session.waitRun(second_run);
    var second_terminal = takeTestTerminal(session, second_run);
    defer second_terminal.deinit();
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), second_terminal.stop_reason);

    var envelope = runtime.takeEvent().?;
    defer envelope.deinit();
    try std.testing.expect(envelope.session_id != 0);
    try std.testing.expectEqual(first_run, envelope.run_id);
    try std.testing.expectEqualStrings("{\"text_chunk\":\"typed event\"}", envelope.json);
    try std.testing.expectEqualStrings("typed event", try textChunk(envelope.event.value));
    var first_end = runtime.takeEvent().?;
    first_end.deinit();
    var second = runtime.takeEvent().?;
    try std.testing.expectEqual(second_run, second.run_id);
    second.deinit();
    try closeSession(session, .session_close);
}

test "saturated event queue waits beyond the old deadline and resumes without poison" {
    for ([_]Plan{ .event_callback, .file_changes_callback }) |plan| {
        fake_core.reset();
        fake_core.setNextPlan(plan);
        const runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_sessions = 1,
            .event_capacity = 2,
            .per_session_event_capacity = 2,
            .control_reserved_capacity = 0,
            .per_session_control_reserved_capacity = 0,
        });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const session = try openSession(runtime);
        const first_run = try submitSession(session, "retain first event");
        try session.waitRun(first_run);
        var first_terminal = takeTestTerminal(session, first_run);
        defer first_terminal.deinit();
        const second_run = try submitSession(session, "wait for consumer");
        try session.waitForState(.running);
        try std.Io.sleep(std.testing.io, .fromMilliseconds(150), .awake);
        try std.testing.expectEqual(lifecycle.SessionState.running, session.snapshot().state);
        var first = runtime.takeEvent().?;
        first.deinit();
        var first_end = runtime.takeEvent().?;
        first_end.deinit();
        try session.waitRun(second_run);
        var terminal = takeTestTerminal(session, second_run);
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
        try std.testing.expectEqual(lifecycle.SessionDisposition.reusable, terminal.session_disposition_at_completion);
        try std.testing.expect(!terminal.event_delivery_lost);
        try std.testing.expect(!terminal.file_changes_lost);
        try std.testing.expect(terminal.termination_signal == null);
        var second = runtime.takeEvent().?;
        defer second.deinit();
        try std.testing.expectEqual(second_run, second.run_id);
        try closeSession(session, .session_close);
    }
}

test "close wakes a saturated event callback without fatal or poison" {
    for ([_]Plan{ .event_callback, .file_changes_callback }) |plan| {
        fake_core.reset();
        fake_core.setNextPlan(plan);
        const runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_sessions = 1,
            .event_capacity = 2,
            .per_session_event_capacity = 2,
            .control_reserved_capacity = 0,
            .per_session_control_reserved_capacity = 0,
        });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const session = try openSession(runtime);
        const first_run = try submitSession(session, "retain first event");
        try session.waitRun(first_run);
        var first_terminal = takeTestTerminal(session, first_run);
        defer first_terminal.deinit();
        const second_run = try submitSession(session, "close while waiting for consumer");
        // The worker publishes .running before calling Core. Wait for the
        // callback itself while the first Run still owns the entire queue.
        try std.testing.expectEqual(@as(usize, 2), runtime.events.pendingForSession(session.id));
        var callback_entered = false;
        for (0..5000) |_| {
            session.mutex.lockUncancelable(std.testing.io);
            callback_entered = session.active_callback_refs != 0;
            session.mutex.unlock(std.testing.io);
            if (callback_entered) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(callback_entered);
        try closeSession(session, .session_close);
        var terminal = takeTestTerminal(session, second_run);
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
        try std.testing.expect(terminal.event_delivery_lost);
        try std.testing.expectEqual(plan == .file_changes_callback, terminal.file_changes_lost);
        try std.testing.expect(terminal.first_callback_rejection == null);
        try std.testing.expectEqual(lifecycle.SessionState.closed, session.snapshot().state);
        var retained = runtime.takeEvent().?;
        defer retained.deinit();
        try std.testing.expectEqual(first_run, retained.run_id);
        var first_end = runtime.takeEvent().?;
        first_end.deinit();
        try std.testing.expect(runtime.takeEvent() == null);
    }
}

test "close returns a matched generated image through the terminal tail when its event cannot enqueue" {
    const Callback = struct {
        session: *lifecycle.Session,
        identity: wire.RunContextV1,
        encoded: []const u8,
        status: u32 = wire.EVENT_FATAL,
        done: std.Io.Event = .unset,
        fn run(self: *@This()) void {
            self.status = lifecycle.Session.onEvent(self.session, &self.identity, sdk.bytesView(self.encoded));
            self.done.set(std.testing.io);
        }
    };
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    fake_core.forced_abort_status = wire.STATUS_TOO_LATE;
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_capacity = 1,
        .per_session_event_capacity = 1,
        .control_reserved_capacity = 0,
        .per_session_control_reserved_capacity = 0,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "retain matched image while closing" });
    var core = ImageRunWork{ .session = session, .id = id };
    {
        const thread = try std.Thread.spawn(.{}, ImageRunWork.execute, .{&core});
        defer thread.join();
        defer fake_core.releaseControlled();
        fake_core.waitRunEntered();
        const receipt = try lifecycle.OutputReceipt.init(@splat(1), "generated-images/tail.png", .{ .size_bytes = 123, .sha256 = @splat(2), .kind = .image, .modified_ns = 0 });
        const content = "{\"status\":\"saved\",\"path\":\"generated-images/tail.png\",\"media_type\":\"image/png\",\"size_bytes\":123}";
        // What GenerateImage holds once its save is checked: the receipt and
        // the exact result the model gets.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
        session.mutex.lockUncancelable(std.testing.io);
        try session.pending_outputs.append(session.agent_runtime.allocator, .{ .serial = 1, .tool = "GenerateImage", .result = digest, .count = 1 });
        try session.pending_receipts.append(session.agent_runtime.allocator, receipt);
        session.mutex.unlock(std.testing.io);
        try runtime.events.enqueue(try fixture.pumpEnvelope(session.id, id, "{\"text_chunk\":\"retained queue owner\"}"));
        var buffer: [1024]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try std.json.Stringify.value(.{ .tool_result = .{ .id = "tail-image", .name = "GenerateImage", .input = "{}", .content = content, .is_error = false } }, .{}, &writer);
        var callback = Callback{ .session = session, .identity = imageIdentity(session, id), .encoded = writer.buffered() };
        const callback_thread = try std.Thread.spawn(.{}, Callback.run, .{&callback});
        defer callback_thread.join();
        defer session.stopEventDelivery();
        var matched = false;
        for (0..5000) |_| {
            session.mutex.lockUncancelable(std.testing.io);
            matched = session.pending_outputs.items[0].matched;
            session.mutex.unlock(std.testing.io);
            if (matched) break;
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        try std.testing.expect(matched);
        const closing = try std.Thread.spawn(.{}, fixture.closeOnThread, .{session});
        defer closing.join();
        defer fake_core.releaseControlled();
        try callback.done.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .boot } });
        try std.testing.expectEqual(wire.EVENT_CONTINUE, callback.status);
        fake_core.releaseControlled();
    }
    var terminal = core.result.?;
    defer terminal.deinit();
    try std.testing.expect(terminal.failure == null);
    try std.testing.expect(terminal.first_callback_rejection == null);
    try std.testing.expect(terminal.event_delivery_lost);
    // Matched, never queued: the receipt is the tail.
    try std.testing.expectEqual(@as(usize, 1), terminal.receipts.unsent.items.len);
    try std.testing.expectEqualStrings("generated-images/tail.png", terminal.receipts.unsent.items[0].pathView());
    try std.testing.expectEqual(@as(usize, 0), session.pending_outputs.items.len);
    var retained = runtime.takeEvent().?;
    retained.deinit();
    try std.testing.expect(runtime.takeEvent() == null);
}

test "ordinary Stop leaves the saturated event callback waiting for consumption" {
    for ([_]Plan{ .event_callback, .file_changes_callback }) |plan| {
        fake_core.reset();
        fake_core.setNextPlan(plan);
        const runtime = try createTestComposition(.{
            .worker_count = 1,
            .queue_capacity = 1,
            .max_sessions = 1,
            .event_capacity = 2,
            .per_session_event_capacity = 2,
            .control_reserved_capacity = 0,
            .per_session_control_reserved_capacity = 0,
        });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const session = try openSession(runtime);
        const first_run = try submitSession(session, "retain first event");
        try session.waitRun(first_run);
        var first_terminal = takeTestTerminal(session, first_run);
        defer first_terminal.deinit();
        const second_run = try submitSession(session, "stop while consumer is active");
        try session.waitForState(.running);
        fake_core.waitRunEntered();
        try cancelSession(session, second_run, .user_cancel);
        var first = runtime.takeEvent().?;
        first.deinit();
        var first_end = runtime.takeEvent().?;
        first_end.deinit();
        try session.waitRun(second_run);
        var terminal = takeTestTerminal(session, second_run);
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
        try std.testing.expect(!terminal.event_delivery_lost);
        try std.testing.expect(!terminal.file_changes_lost);
        var second = runtime.takeEvent().?;
        defer second.deinit();
        try std.testing.expectEqual(second_run, second.run_id);
        try closeSession(session, .session_close);
    }
}

test "file changes that cannot fit the entire queue degrade without waiting" {
    fake_core.reset();
    fake_core.setNextPlan(.file_changes_callback);
    const runtime = try fixture.createTestRuntime(.{
        .max_sessions = 1,
        .event_bytes = 128,
        .per_session_event_bytes = 128,
        .control_reserved_bytes = 0,
        .per_session_control_reserved_bytes = 0,
    });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "supplemental event exceeds the entire usable byte budget" });
    var run = try session.beginRun(id);
    var terminal = run.execute();
    run.deinit();
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), terminal.stop_reason);
    try std.testing.expect(terminal.termination_signal == null);
    try std.testing.expect(terminal.file_changes_lost);
    try std.testing.expect(terminal.first_callback_rejection == null);
    try std.testing.expectEqual(lifecycle.SessionDisposition.reusable, terminal.session_disposition_at_completion);
    var terminal_event = runtime.takeEvent().?;
    terminal_event.deinit();
    try std.testing.expect(runtime.takeEvent() == null);
    try session.close(.session_close);
}

test "UI request validates identity and close wakes a suspended callback" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 3 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const answered = try openSession(runtime);
    const run_id = try submitSession(answered, "request UI");
    try answered.waitForState(.waiting_ui);
    const request_id = answered.pendingUiRequest().?;
    var pending = try answered.copyPendingUiRequest(std.testing.allocator);
    defer pending.deinit();
    try std.testing.expectEqual(run_id, pending.run_id);
    try std.testing.expectEqual(request_id, pending.request_id);
    var decoded = try sdk.decodeUiRequest(std.testing.allocator, pending.json);
    defer decoded.deinit();
    try std.testing.expectEqual(std.meta.Tag(sdk.UiRequest).permission, std.meta.activeTag(decoded.value));
    try std.testing.expectError(error.StaleUiResponse, answered.respondPermission(run_id + 1, request_id, .allow_once));
    try std.testing.expectError(error.StaleUiResponse, answered.respondPermission(run_id, request_id + 1, .allow_once));
    try std.testing.expectError(error.InvalidUiResponse, answered.respondPermission(run_id, request_id, .allow_tool));
    try std.testing.expectError(error.InvalidUiResponse, answered.respondPermission(run_id, request_id, .deny_tool));
    try answered.respondPermission(run_id, request_id, .allow_session);
    try std.testing.expectError(error.StaleUiResponse, answered.respondPermission(run_id, request_id, .allow_once));
    fake_core.releaseControlled();
    try answered.waitRun(run_id);
    fake_core.lock();
    const permission_response_valid = fake_core.permission_response_valid;
    fake_core.unlock();
    try std.testing.expect(permission_response_valid);
    try closeSession(answered, .session_close);

    fake_core.setNextPlan(.ui_wait);
    const closing = try openSession(runtime);
    _ = try submitSession(closing, "close while UI waits");
    const closing_run = closing.snapshot().active_run_id;
    try closing.waitForState(.waiting_ui);
    try closeSession(closing, .session_close);
    var closing_terminal = takeTestTerminal(closing, closing_run);
    defer closing_terminal.deinit();
    const snapshot = closing.snapshot();
    try std.testing.expectEqual(lifecycle.SessionState.closed, snapshot.state);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .session_close },
        closing_terminal.termination_signal.?,
    );
    // The close cut the wait short: cancelled, not "nobody could be asked".
    try expectUiCallbacks(.{ .answered = 1, .cancelled = 1 });

    fake_core.setNextPlan(.ui_wait);
    const cancelled = try openSession(runtime);
    const cancelled_run = try submitSession(cancelled, "cancel while UI waits");
    try cancelled.waitForState(.waiting_ui);
    try cancelSession(cancelled, cancelled_run, .user_cancel);
    try cancelled.waitRun(cancelled_run);
    var cancelled_terminal = takeTestTerminal(cancelled, cancelled_run);
    defer cancelled_terminal.deinit();
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .user_cancel },
        cancelled_terminal.termination_signal.?,
    );
    try std.testing.expect(cancelled_terminal.failure == null);
    // So did the stop.
    try expectUiCallbacks(.{ .answered = 1, .cancelled = 2 });
    try closeSession(cancelled, .session_close);
}

test "Runtime shutdown ends a suspended UI callback as cancelled" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "shut down while UI waits");
    try session.waitForState(.waiting_ui);
    try shutdownTestComposition(runtime);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .app_shutdown },
        terminal.termination_signal.?,
    );
    try expectUiCallbacks(.{ .cancelled = 1 });
}

/// How the UI callbacks of the fake Core's Runs have returned so far.
fn expectUiCallbacks(expected: struct {
    answered: usize = 0,
    unavailable: usize = 0,
    cancelled: usize = 0,
    fatal: usize = 0,
}) !void {
    fake_core.lock();
    const answered = fake_core.ui_answered_callbacks;
    const unavailable = fake_core.ui_unavailable_callbacks;
    const cancelled = fake_core.ui_cancelled_callbacks;
    const fatal = fake_core.ui_fatal_callbacks;
    fake_core.unlock();
    try std.testing.expectEqual(expected.answered, answered);
    try std.testing.expectEqual(expected.unavailable, unavailable);
    try std.testing.expectEqual(expected.cancelled, cancelled);
    try std.testing.expectEqual(expected.fatal, fatal);
}

test "Product UI identity collision fails and poisons the active Run" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "request colliding UI identity");
    try session.waitForState(.waiting_ui);

    try session.failUiRequestIdentityContract(run_id);
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .dependency_contract),
        terminal.failure,
    );
    // The termination it requests does not make the wait a cancelled one:
    // a broken identity is fatal.
    try expectUiCallbacks(.{ .fatal = 1 });
    try std.testing.expectEqual(
        lifecycle.SessionDisposition.poisoned,
        terminal.session_disposition_at_completion,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try closeSession(session, .session_close);
}

test "Session UI requests allocate above the Product history floor" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const workspace_root = if (std.fs.path.sep == '\\')
        "C:\\tmp\\metawork-gate2"
    else
        "/tmp/metawork-gate2";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .disabled,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .{ .temporary = temporary_root },
        },
        .operation_id_floor = .{ .last_ui_request_id = 7 },
    });
    const run_id = try submitSession(session, "request UI after restored Product history");
    try session.waitForState(.waiting_ui);
    const request_id = session.pendingUiRequest().?;
    try std.testing.expectEqual(@as(u64, 8), request_id);
    try session.respondPermission(run_id, request_id, .allow_once);
    fake_core.releaseControlled();
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    terminal.deinit();
    try closeSession(session, .session_close);
}

test "cancelling one request ends that wait alone: the Run goes on and its next request is asked and answered" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait_repeated);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "the first request is dropped");
    try session.waitForState(.waiting_ui);
    const first = session.pendingUiRequest() orelse return error.TestExpectedPendingUi;
    try std.testing.expectError(error.StaleUiResponse, session.cancelUiRequest(run_id, first + 1));
    try session.cancelUiRequest(run_id, first);
    // An answer that comes later finds the request gone.
    try std.testing.expectError(error.StaleUiResponse, session.respondPermission(run_id, first, .allow_once));
    var asked = fixture.default_wakes.begin();
    while (session.pendingUiRequest() == null) try asked.next();
    const second = session.pendingUiRequest().?;
    try std.testing.expect(second > first);
    try session.respondPermission(run_id, second, .allow_once);
    fake_core.releaseControlled();
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expect(terminal.termination_signal == null);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), terminal.stop_reason);
    fake_core.lock();
    defer fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), fake_core.ui_cancelled_callbacks);
    try std.testing.expectEqual(@as(usize, 1), fake_core.decoded_permission_answers);
}

test "a Run already asked to end waits on no further request, whatever ended it" {
    // A Host failure is recorded without asking Core to abort.
    for ([_]enum { stop, host_failure }{ .stop, .host_failure }) |cause| {
        errdefer std.debug.print("ended by {t}\n", .{cause});
        fake_core.reset();
        fake_core.setNextPlan(.ui_wait_repeated);
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        const session = try openSession(runtime);
        const run_id = try submitSession(session, "two requests in one batch");
        try session.waitForState(.waiting_ui);
        const first = session.pendingUiRequest().?;
        switch (cause) {
            .stop => try session.requestTermination(run_id, .{ .interrupted = .user_cancel }),
            .host_failure => {
                session.recordTerminationSignal(.{ .event_pump_failure = .allocation });
                try session.respondPermission(run_id, first, .deny_once);
            },
        }
        fake_core.releaseControlled();
        // Until the first wait is over, the Session still reads as waiting.
        while (session.waitForState(.waiting_ui)) |_| : (std.Thread.yield() catch {}) {
            if (session.pendingUiRequest()) |waiting| if (waiting != first) return error.RequestWaitsInAnEndedRun;
        } else |err| try std.testing.expectEqual(error.StateNotReached, err);
        try session.waitRun(run_id);
        var terminal = takeTestTerminal(session, run_id);
        defer terminal.deinit();
        // The refused request is no fault of the Agent's or of Core's.
        try std.testing.expectEqual(cause == .host_failure, terminal.termination_signal.? != .interrupted);
        try std.testing.expect(terminal.failure == null);
    }
}

test "an unanswered release ends the wait as unavailable, encodes nothing and lets the Run finish" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "nobody answers this request");
    try session.waitForState(.waiting_ui);
    const request_id = session.pendingUiRequest() orelse return error.TestExpectedPendingUi;

    // Only the pending request of the active Run can be released.
    try std.testing.expectError(error.StaleUiResponse, session.releaseUiUnanswered(run_id + 1, request_id));
    try std.testing.expectError(error.StaleUiResponse, session.releaseUiUnanswered(run_id, request_id + 1));
    try std.testing.expectEqual(@as(?u64, request_id), session.pendingUiRequest());

    try session.releaseUiUnanswered(run_id, request_id);
    // Released once: the same request is now stale, for an answer too.
    try std.testing.expectError(error.StaleUiResponse, session.releaseUiUnanswered(run_id, request_id));
    try std.testing.expectError(error.StaleUiResponse, session.respondPermission(run_id, request_id, .allow_once));
    fake_core.releaseControlled();
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    // The Run is not stopped: nothing requested a termination.
    try std.testing.expect(terminal.termination_signal == null);
    try std.testing.expect(terminal.failure == null);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), terminal.stop_reason);
    try std.testing.expect(session.pendingUiRequest() == null);

    fake_core.lock();
    const decoded_answers = fake_core.decoded_permission_answers;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), decoded_answers);
    // Product judged that nobody would answer: unavailable, not cancelled.
    try expectUiCallbacks(.{ .unavailable = 1 });
    try closeSession(session, .session_close);
}

test "a scheduled Task's Session publishes its permission request and waits like any other" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const workspace_root = if (std.fs.path.sep == '\\')
        "C:\\tmp\\metawork-gate2"
    else
        "/tmp/metawork-gate2";
    const temporary_root = if (std.fs.path.sep == '\\') "C:\\tmp" else "/tmp";
    // What Product opens for a schedule: the same options as any Task.
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .accept_edits,
        .shell_policy = .unrestricted,
        .workspace = .{
            .canonical_root = workspace_root,
            .trust = .{ .temporary = temporary_root },
        },
    });
    const run_id = try submitSession(session, "a scheduled run asks");
    try session.waitForState(.waiting_ui);
    const request_id = session.pendingUiRequest() orelse return error.TestExpectedPendingUi;
    // The request waits; nothing ends the Run on its own.
    std.Io.Timeout.sleep(.{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(50),
        .clock = .awake,
    } }, std.testing.io) catch {};
    try std.testing.expectEqual(@as(?u64, request_id), session.pendingUiRequest());
    fake_core.lock();
    const ui_unavailable_callbacks = fake_core.ui_unavailable_callbacks;
    const abort_calls = fake_core.abort_calls;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), ui_unavailable_callbacks);
    try std.testing.expectEqual(@as(usize, 0), abort_calls);
    try session.respondPermission(run_id, request_id, .allow_once);
    fake_core.releaseControlled();
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expect(terminal.termination_signal == null);
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), terminal.stop_reason);
    try closeSession(session, .session_close);
}

test "MetaWork Agent rejects structured questions before product projection" {
    fake_core.reset();
    fake_core.setNextPlan(.ask_question);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "attempt structured question");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .callback_failure = .ui },
        terminal.termination_signal.?,
    );
    try std.testing.expect(session.pendingUiRequest() == null);
    fake_core.lock();
    const fatal_callbacks = fake_core.ui_fatal_callbacks;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), fatal_callbacks);
    try closeSession(session, .session_close);
}

test "Session permission grants are reused only by AgentCore within that Session" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait_twice);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 2, .max_sessions = 3 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    const session = try openSession(runtime);
    const first_run = try submitSession(session, "grant session permission");
    try session.waitForState(.waiting_ui);
    const first_request = session.pendingUiRequest().?;
    try session.respondPermission(first_run, first_request, .allow_session);
    fake_core.releaseControlled();
    try session.waitRun(first_run);
    var first_terminal = takeTestTerminal(session, first_run);
    first_terminal.deinit();

    const second_run = try submitSession(session, "reuse session permission");
    try session.waitRun(second_run);
    var second_terminal = takeTestTerminal(session, second_run);
    second_terminal.deinit();
    fake_core.lock();
    const same_session_callbacks = fake_core.permission_callback_count;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), same_session_callbacks);
    try closeSession(session, .session_close);

    fake_core.setNextPlan(.ui_wait_twice);
    const fresh_session = try openSession(runtime);
    const fresh_run = try submitSession(fresh_session, "fresh session permission");
    try fresh_session.waitForState(.waiting_ui);
    const fresh_request = fresh_session.pendingUiRequest().?;
    try fresh_session.respondPermission(fresh_run, fresh_request, .allow_session);
    fake_core.releaseControlled();
    try fresh_session.waitRun(fresh_run);
    var fresh_terminal = takeTestTerminal(fresh_session, fresh_run);
    fresh_terminal.deinit();
    fake_core.lock();
    const cross_session_callbacks = fake_core.permission_callback_count;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 2), cross_session_callbacks);
    try closeSession(fresh_session, .session_close);
}

test "permission callback request identity mismatch fails closed" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    for ([_]Plan{ .wrong_ui_request_run_id, .wrong_ui_request_session_id }) |plan| {
        fake_core.setNextPlan(plan);
        const session = try openSession(runtime);
        const run_id = try submitSession(session, "reject mismatched permission identity");
        try session.waitRun(run_id);
        var terminal = takeTestTerminal(session, run_id);
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
        try std.testing.expectEqual(
            @as(?lifecycle.TerminalFailure, .dependency_contract),
            terminal.failure,
        );
        try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
        try closeSession(session, .session_close);
    }
}

test "Core identity failure discards an accepted UI permission response" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    var notifier = UiAnswerThenIdentityMismatch{};
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{
            .context = &notifier,
            .notify_fn = UiAnswerThenIdentityMismatch.notify,
        },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    notifier.session = session;

    const run_id = try submitSession(session, "reject permission after identity failure");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();

    try std.testing.expect(notifier.invoked);
    try std.testing.expect(!notifier.failed);
    try std.testing.expectEqual(@as(?u32, wire.EVENT_FATAL), notifier.mismatch_status);
    try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .dependency_contract),
        terminal.failure,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try std.testing.expect(session.pendingUiRequest() == null);

    fake_core.lock();
    const answered_callbacks = fake_core.ui_answered_callbacks;
    const fatal_callbacks = fake_core.ui_fatal_callbacks;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), answered_callbacks);
    try std.testing.expectEqual(@as(usize, 1), fatal_callbacks);
    try std.testing.expectError(error.SessionPoisoned, submitSession(session, "must remain poisoned"));
    try closeSession(session, .session_close);
}

test "UI wait has no deadline and malformed UI fails the Run" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 2,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const waiting = try openSession(runtime);
    const wait_run = try submitSession(waiting, "wait for the user");
    try waiting.waitForState(.waiting_ui);
    // No expiry timer exists any more: well past the former test deadline
    // the request must still be pending, and only an answer ends the wait.
    std.Io.Timeout.sleep(.{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(120),
        .clock = .awake,
    } }, std.testing.io) catch {};
    const request_id = waiting.pendingUiRequest() orelse
        return error.TestExpectedPendingUi;
    try waiting.respondPermission(wait_run, request_id, .allow_once);
    fake_core.releaseControlled();
    try waiting.waitRun(wait_run);
    var wait_terminal = takeTestTerminal(waiting, wait_run);
    defer wait_terminal.deinit();
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), wait_terminal.stop_reason);
    try closeSession(waiting, .session_close);

    fake_core.setNextPlan(.malformed_ui_callback);
    const malformed = try openSession(runtime);
    const malformed_run = try submitSession(malformed, "malformed UI request");
    try malformed.waitRun(malformed_run);
    var malformed_terminal = takeTestTerminal(malformed, malformed_run);
    defer malformed_terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), malformed_terminal.raw_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .callback_failure = .ui },
        malformed_terminal.termination_signal.?,
    );
    try closeSession(malformed, .session_close);
}

test "UI notification failure is a typed fatal terminal signal" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{
            .context = null,
            .notify_fn = unavailableEventConsumer,
        },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "notification cannot reach canonical consumer");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_CALLBACK_FAILED), terminal.raw_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{
            .event_consumer_notification_failure = .unavailable,
        },
        terminal.termination_signal.?,
    );
    try closeSession(session, .session_close);
}

test "closed event consumer aborts without fatal and preserves the pump-owned event" {
    fake_core.reset();
    fake_core.setNextPlan(.event_callback);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{
            .context = null,
            .notify_fn = unavailableEventConsumer,
        },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "closed notification path retains owned event");
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .session_close },
        terminal.termination_signal.?,
    );
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
    try std.testing.expectEqual(lifecycle.SessionDisposition.reusable, terminal.session_disposition_at_completion);
    try std.testing.expect(terminal.first_callback_rejection == null);
    var retained = runtime.takeEvent() orelse return error.ExpectedOwnedEvent;
    defer retained.deinit();
    try std.testing.expectEqual(session.id, retained.session_id);
    try std.testing.expectEqual(run_id, retained.run_id);
    try closeSession(session, .session_close);
}

test "UI response encoding is bounded before ownership transfer" {
    fake_core.reset();
    fake_core.setNextPlan(.ui_wait);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .max_ui_response_bytes = 8,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "bound response");
    try session.waitForState(.waiting_ui);
    const request_id = session.pendingUiRequest().?;
    try std.testing.expectError(
        error.InvalidUiResponse,
        session.respondPermission(run_id, request_id, .allow_once),
    );
    try std.testing.expectEqual(request_id, session.pendingUiRequest().?);
    try cancelSession(session, run_id, .user_cancel);
    try session.waitRun(run_id);
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .user_cancel },
        terminal.termination_signal.?,
    );
    try closeSession(session, .session_close);
}

test "status is validated before RunResult and invalid results poison the Session" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 16 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    const cases = [_]struct {
        plan: Plan,
        expected_status: u32,
        expected_stop: ?u32,
    }{
        .{ .plan = .unknown_stop_result, .expected_status = wire.STATUS_OK, .expected_stop = 42 },
        .{ .plan = .budget_stop_result, .expected_status = wire.STATUS_OK, .expected_stop = wire.STOP_BUDGET },
        .{ .plan = .backgrounded_stop_result, .expected_status = wire.STATUS_OK, .expected_stop = wire.STOP_BACKGROUNDED },
        .{ .plan = .unexpected_transcript_write, .expected_status = wire.STATUS_OK, .expected_stop = null },
        .{ .plan = .invalid_result_layout, .expected_status = wire.STATUS_OK, .expected_stop = null },
        .{ .plan = .invalid_checkpoint_outcome, .expected_status = wire.STATUS_OK, .expected_stop = null },
        .{ .plan = .invalid_result_flags, .expected_status = wire.STATUS_OK, .expected_stop = null },
        .{ .plan = .mismatched_checkpoint_outcome, .expected_status = wire.STATUS_OK, .expected_stop = wire.STOP_END_TURN },
        .{ .plan = .checkpoint_budget_required_invalid_result, .expected_status = wire.STATUS_CHECKPOINT_BUDGET_REQUIRED, .expected_stop = null },
        .{ .plan = .unknown_status, .expected_status = 42, .expected_stop = null },
        .{ .plan = .stale_compact_status, .expected_status = wire.STATUS_STALE_COMPACT, .expected_stop = null },
        .{ .plan = .image_input_unsupported_status, .expected_status = wire.STATUS_IMAGE_INPUT_UNSUPPORTED, .expected_stop = null },
        .{ .plan = .image_input_capability_unknown_status, .expected_status = wire.STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN, .expected_stop = null },
        .{ .plan = .unexpected_input_receipt, .expected_status = wire.STATUS_OK, .expected_stop = null },
        .{ .plan = .unexpected_input_receipt_failure, .expected_status = wire.STATUS_RESOURCE_LIMIT, .expected_stop = null },
    };
    for (cases) |case| {
        fake_core.setNextPlan(case.plan);
        const session = try openSession(runtime);
        const run_id = try submitSession(session, "validate result boundary");
        try session.waitRun(run_id);
        var terminal = takeTestTerminal(session, run_id);
        defer terminal.deinit();
        const snapshot = session.snapshot();
        try std.testing.expectEqual(@as(?u32, case.expected_status), terminal.raw_status_code);
        try std.testing.expectEqual(case.expected_stop, terminal.raw_stop_reason_code);
        try std.testing.expectEqual(
            @as(?lifecycle.TerminalFailure, .dependency_contract),
            terminal.failure,
        );
        if (case.expected_status != wire.STATUS_OK and
            case.expected_status != wire.STATUS_CHECKPOINT_BUDGET_REQUIRED)
            try std.testing.expectEqual(
                @as(?lifecycle.DurableBudgetObservation, null),
                terminal.durable_budget,
            );
        try std.testing.expectEqual(lifecycle.SessionState.poisoned, snapshot.state);
        try std.testing.expectError(error.SessionPoisoned, submitSession(session, "must not continue"));
        try closeSession(session, .session_close);
    }
}

test "checkpoint outcomes are typed and budget admission remains retryable" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 3 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }

    fake_core.setNextPlan(.checkpoint_budget_required);
    const budget_session = try openSession(runtime);
    const budget_run = try submitSession(budget_session, "require checkpoint before admission");
    try budget_session.waitRun(budget_run);
    var budget_terminal = takeTestTerminal(budget_session, budget_run);
    defer budget_terminal.deinit();
    try std.testing.expectEqual(
        @as(?sdk.Status, .checkpoint_budget_required),
        budget_terminal.abi_status,
    );
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .abi_status),
        budget_terminal.failure,
    );
    try std.testing.expectEqualDeep(
        @as(?lifecycle.DurableBudgetObservation, .{
            .durable_usage_bytes = 4096,
            .required_checkpoint_bytes = 8192,
        }),
        budget_terminal.durable_budget,
    );
    try std.testing.expectEqual(lifecycle.SessionState.idle, budget_session.snapshot().state);
    fake_core.setSessionPlan(.immediate);
    const retry_run = try submitSession(budget_session, "retry after product checkpoint handling");
    try budget_session.waitRun(retry_run);
    var retry_terminal = takeTestTerminal(budget_session, retry_run);
    defer retry_terminal.deinit();
    try std.testing.expectEqual(@as(?sdk.StopReason, .end_turn), retry_terminal.stop_reason);
    try std.testing.expect(retry_terminal.durable_budget != null);
    try closeSession(budget_session, .session_close);

    const terminal_cases = [_]struct {
        plan: Plan,
        expected: sdk.StopReason,
    }{
        .{ .plan = .checkpoint_budget_exhausted, .expected = .checkpoint_budget_exhausted },
        .{ .plan = .checkpoint_resource_limit, .expected = .checkpoint_resource_limit },
    };
    for (terminal_cases) |case| {
        fake_core.setNextPlan(case.plan);
        const session = try openSession(runtime);
        const run_id = try submitSession(session, "validate checkpoint terminal outcome");
        try session.waitRun(run_id);
        var terminal = takeTestTerminal(session, run_id);
        defer terminal.deinit();
        try std.testing.expectEqual(@as(?sdk.StopReason, case.expected), terminal.stop_reason);
        try std.testing.expectEqual(@as(?lifecycle.TerminalFailure, null), terminal.failure);
        try closeSession(session, .session_close);
    }
}

test "checkpoint export streams bytes and accepts opaque generation zero" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    defer closeSession(session, .session_close) catch unreachable;
    var collector = CheckpointCollector{};
    var outcome = try session.exportCheckpoint(
        checkpoint_test_limits,
        collector.sink(),
        0,
        0,
        "fixture-model",
    );
    defer outcome.deinit();
    switch (outcome) {
        .success => |success| {
            try std.testing.expectEqual(@as(u64, 0), success.checkpoint.generation);
            try std.testing.expectEqual(@as(u64, collector.len), success.checkpoint.total_bytes);
            try std.testing.expectEqualStrings("fixture-checkpoint", collector.bytes[0..collector.len]);
            try std.testing.expectEqualStrings("fixture-model", success.description.model);
        },
        .failure => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
}

test "checkpoint restore installs one exact logical Session and continues identities" {
    for (session_protocol_cases) |case| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(3);
        fake_core.setRestoreHistory(7, 2);
        const runtime = try createTestRuntime(.{ .max_sessions = 2 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
        var options = restoreOptions(
            source.source(),
            "000000000000000000000001",
            7,
            2,
        );
        options.session.model_binding.target.protocol = case.protocol;
        var provider_id = "service-instance-b".*;
        options.session.model_binding.target.provider_id = &provider_id;
        const route = try runtime.restoreSessionRoute(options);
        @memset(&provider_id, 'x');
        try std.testing.expectEqualStrings("service-instance-b", route.session.provider_id);
        try std.testing.expectEqual(case.protocol, route.session.protocol);
        try std.testing.expectEqual(@as(?u32, case.provider_code), fake_core.last_restored_provider_kind_code);
        try std.testing.expectEqual(@as(?u32, case.protocol_code), fake_core.last_restored_protocol_kind_code);
        try std.testing.expectEqual(@as(usize, 1), fake_core.checkpoint_restores);
        try std.testing.expectEqual(@as(u64, 1), route.id);
        try std.testing.expectEqual(lifecycle.CheckpointRestoreHealth.complete, route.report.health);
        try std.testing.expectEqual(@as(u64, 3), route.report.checkpoint_generation);
        try std.testing.expectEqual(source.bytes.len, source.offset);
        const next_run_id = try route.session.prepareRun(.{ .text = "continue" });
        try std.testing.expectEqual(@as(u64, 8), next_run_id);
        try route.session.cancelPreparedRun(next_run_id);
        try closeSession(route.session, .session_close);
        try runtime.releaseClosedSession(route.session);
    }
}

test "a Runtime started above a floor issues its route ids above it" {
    // An execution process started after another one died must not hand a
    // new Session an id a Task still holds from the dead process: Product
    // routes events by that id.
    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    fake_core.setRestoreHistory(7, 2);
    const floor: u64 = 1 << 32;
    const runtime = try createTestRuntime(.{ .max_sessions = 2, .session_id_floor = floor });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    const route = try runtime.restoreSessionRoute(restoreOptions(
        source.source(),
        "000000000000000000000001",
        7,
        2,
    ));
    try std.testing.expectEqual(floor + 1, route.id);
    try closeSession(route.session, .session_close);
    try runtime.releaseClosedSession(route.session);
}

test "checkpoint restore keeps expectation at checkpoint while allocating above Product history" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    fake_core.setRestoreHistory(1, 1);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    var options = restoreOptions(
        source.source(),
        "000000000000000000000001",
        1,
        1,
    );
    options.session.operation_id_floor = .{
        .last_run_id = 3,
        .last_compact_id = 4,
        .last_ui_request_id = 7,
    };
    const route = try runtime.restoreSessionRoute(options);
    fake_core.setSessionPlan(.ui_wait);
    const run_id = try route.session.prepareRun(.{ .text = "continue after excluded history" });
    try std.testing.expectEqual(@as(u64, 4), run_id);
    try route.session.cancelPreparedRun(run_id);
    const compact_id = try route.session.prepareCompact();
    try std.testing.expectEqual(@as(u64, 5), compact_id);
    try route.session.cancelPreparedCompact(compact_id);
    const permission_run_id = try submitSession(route.session, "request UI after excluded history");
    try route.session.waitForState(.waiting_ui);
    const request_id = route.session.pendingUiRequest().?;
    try std.testing.expectEqual(@as(u64, 8), request_id);
    try route.session.respondPermission(permission_run_id, request_id, .allow_once);
    fake_core.releaseControlled();
    try route.session.waitRun(permission_run_id);
    var terminal = takeTestTerminal(route.session, permission_run_id);
    terminal.deinit();
    try closeSession(route.session, .session_close);
    try runtime.releaseClosedSession(route.session);
}

test "Runtime shutdown waits for restore and rejects its late candidate" {
    const RestoreHarness = struct {
        runtime: *lifecycle.Runtime,
        source: *CheckpointRestoreSource,
        result: std.atomic.Value(enum(u8) { pending, rejected, unexpected }) = .init(.pending),

        fn run(self: *@This()) void {
            _ = self.runtime.restoreSessionRoute(restoreOptions(
                self.source.source(),
                "000000000000000000000001",
                0,
                0,
            )) catch |err| {
                self.result.store(
                    if (err == error.RuntimeShuttingDown) .rejected else .unexpected,
                    .release,
                );
                return;
            };
            self.result.store(.unexpected, .release);
        }
    };
    const ShutdownHarness = struct {
        runtime: *lifecycle.Runtime,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.runtime.shutdown() catch self.failed.store(true, .release);
        }
    };

    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    fake_core.setRestoreHistory(0, 0);
    fake_core.armControlledRestore();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    var runtime_live = true;
    defer if (runtime_live) {
        runtime.shutdown() catch {};
        runtime.deinit();
    };
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    var restore_harness = RestoreHarness{ .runtime = runtime, .source = &source };
    const restore_thread = try std.Thread.spawn(.{}, RestoreHarness.run, .{&restore_harness});
    fake_core.waitUntilRestoreEntered();
    try std.testing.expectError(error.SessionCapacity, openSession(runtime));

    var shutdown_harness = ShutdownHarness{ .runtime = runtime };
    const shutdown_thread = try std.Thread.spawn(.{}, ShutdownHarness.run, .{&shutdown_harness});
    // Yielding a fixed number of times does not establish that the other
    // thread entered shutdown. Observe its admission barrier before releasing
    // the restore candidate, otherwise this test races a valid early restore.
    while (!runtime.shutting_down.load(.acquire)) std.Thread.yield() catch {};
    fake_core.lock();
    const destroyed_while_restore_blocked = fake_core.runtime_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), destroyed_while_restore_blocked);

    fake_core.releaseControlledRestore();
    restore_thread.join();
    shutdown_thread.join();
    try std.testing.expectEqual(.rejected, restore_harness.result.load(.acquire));
    try std.testing.expect(!shutdown_harness.failed.load(.acquire));
    fake_core.lock();
    const restored = fake_core.checkpoint_restores;
    const sessions_destroyed = fake_core.session_destroyed;
    const runtimes_destroyed = fake_core.runtime_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), restored);
    try std.testing.expectEqual(@as(usize, 1), sessions_destroyed);
    try std.testing.expectEqual(@as(usize, 1), runtimes_destroyed);
    runtime.deinit();
    runtime_live = false;
}

test "Runtime shutdown waits for identity update and rejects its late candidate" {
    const RestoreHarness = struct {
        runtime: *lifecycle.Runtime,
        source: *CheckpointRestoreSource,
        result: std.atomic.Value(enum(u8) { pending, rejected, unexpected }) = .init(.pending),

        fn run(self: *@This()) void {
            _ = self.runtime.restoreSessionRoute(restoreOptions(
                self.source.source(),
                "000000000000000000000001",
                0,
                0,
            )) catch |err| {
                self.result.store(
                    if (err == error.RuntimeShuttingDown) .rejected else .unexpected,
                    .release,
                );
                return;
            };
            self.result.store(.unexpected, .release);
        }
    };
    const ShutdownHarness = struct {
        runtime: *lifecycle.Runtime,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            self.runtime.shutdown() catch self.failed.store(true, .release);
        }
    };

    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    fake_core.setRestoreHistory(0, 0);
    fake_core.armControlledPrompt();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    var runtime_live = true;
    defer if (runtime_live) {
        runtime.shutdown() catch {};
        runtime.deinit();
    };
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    var restore_harness = RestoreHarness{ .runtime = runtime, .source = &source };
    const restore_thread = try std.Thread.spawn(.{}, RestoreHarness.run, .{&restore_harness});
    fake_core.waitUntilPromptEntered();
    try std.testing.expectError(error.SessionCapacity, openSession(runtime));

    var shutdown_harness = ShutdownHarness{ .runtime = runtime };
    const shutdown_thread = try std.Thread.spawn(.{}, ShutdownHarness.run, .{&shutdown_harness});
    // Yielding a fixed number of times does not establish that the other
    // thread entered shutdown. Observe its admission barrier before releasing
    // the restore candidate, otherwise this test races a valid early restore.
    while (!runtime.shutting_down.load(.acquire)) std.Thread.yield() catch {};
    fake_core.lock();
    const destroyed_while_restore_blocked = fake_core.runtime_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), destroyed_while_restore_blocked);

    fake_core.releaseControlledPrompt();
    restore_thread.join();
    shutdown_thread.join();
    try std.testing.expectEqual(.rejected, restore_harness.result.load(.acquire));
    try std.testing.expect(!shutdown_harness.failed.load(.acquire));
    fake_core.lock();
    const restored = fake_core.checkpoint_restores;
    const sessions_destroyed = fake_core.session_destroyed;
    const runtimes_destroyed = fake_core.runtime_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), restored);
    try std.testing.expectEqual(@as(usize, 1), sessions_destroyed);
    try std.testing.expectEqual(@as(usize, 1), runtimes_destroyed);
    runtime.deinit();
    runtime_live = false;
}

test "restore cleanup failure remains Runtime-owned until shutdown" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    fake_core.setRestoreHistory(0, 0);
    fake_core.forceNextSessionDestroyStatus(wire.STATUS_BUSY);
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    var runtime_live = true;
    defer if (runtime_live) {
        runtime.shutdown() catch {};
        runtime.deinit();
    };
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    try std.testing.expectError(
        error.RestoreContractFailed,
        runtime.restoreSessionRoute(restoreOptions(
            source.source(),
            "ffffffffffffffffffffffff",
            0,
            0,
        )),
    );
    fake_core.lock();
    const destroyed_before_shutdown = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), destroyed_before_shutdown);
    try runtime.shutdown();
    fake_core.lock();
    const destroyed_after_shutdown = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), destroyed_after_shutdown);
    runtime.deinit();
    runtime_live = false;
}

test "checkpoint description cannot change the bound logical Session identity" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    defer closeSession(session, .session_close) catch unreachable;
    var collector = CheckpointCollector{};
    var first = try session.exportCheckpoint(
        checkpoint_test_limits,
        collector.sink(),
        0,
        0,
        "fixture-model",
    );
    switch (first) {
        .success => {},
        .failure => return error.TestUnexpectedResult,
    }
    first.deinit();

    fake_core.setCheckpointGeneration(1);
    fake_core.mismatchNextCheckpointDescriptionSessionId();
    collector = .{};
    var second = try session.exportCheckpoint(
        checkpoint_test_limits,
        collector.sink(),
        0,
        0,
        "fixture-model",
    );
    defer second.deinit();
    switch (second) {
        .failure => |failure| try std.testing.expectEqual(
            lifecycle.CheckpointFailureReason.dependency_contract,
            failure.reason,
        ),
        .success => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
}

test "checkpoint IO and product limits keep Session reusable" {
    const cases = [_]struct {
        status: ?u32 = null,
        sink_result: lifecycle.CheckpointSinkWriteResult,
        expected: lifecycle.CheckpointFailureReason,
    }{
        .{ .sink_result = .cancelled, .expected = .cancelled },
        .{ .sink_result = .io_failed, .expected = .io_failed },
        .{ .status = wire.STATUS_INVALID_ARGUMENT, .sink_result = .ok, .expected = .invalid_argument },
        .{ .status = wire.STATUS_RESOURCE_LIMIT, .sink_result = .ok, .expected = .resource_limit },
        .{ .status = wire.STATUS_BUSY, .sink_result = .ok, .expected = .busy },
    };
    for (cases) |case| {
        fake_core.reset();
        if (case.status) |status| fake_core.forceNextCheckpointExportStatus(status);
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        defer closeSession(session, .session_close) catch unreachable;
        var collector = CheckpointCollector{ .result = case.sink_result };
        var outcome = try session.exportCheckpoint(
            checkpoint_test_limits,
            collector.sink(),
            0,
            0,
            "fixture-model",
        );
        defer outcome.deinit();
        switch (outcome) {
            .failure => |failure| {
                try std.testing.expectEqual(case.expected, failure.reason);
                try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
            },
            .success => return error.TestUnexpectedResult,
        }
    }
}

test "checkpoint Core fatal and entry-illegal statuses close Session admission" {
    const statuses = [_]u32{
        wire.STATUS_OUT_OF_MEMORY,
        wire.STATUS_CORE_ERROR,
        wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
        wire.STATUS_CHECKPOINT_CORRUPT,
        wire.STATUS_CHECKPOINT_UNSUPPORTED,
        wire.STATUS_CHECKPOINT_INCOMPATIBLE,
        wire.STATUS_LOGICAL_SESSION_CONFLICT,
        wire.STATUS_IMAGE_INPUT_UNSUPPORTED,
    };
    for (statuses) |status| {
        fake_core.reset();
        fake_core.forceNextCheckpointExportStatus(status);
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        defer closeSession(session, .session_close) catch unreachable;
        var collector = CheckpointCollector{};
        var outcome = try session.exportCheckpoint(
            checkpoint_test_limits,
            collector.sink(),
            0,
            0,
            "fixture-model",
        );
        defer outcome.deinit();
        switch (outcome) {
            .failure => |failure| {
                if (status == wire.STATUS_CHECKPOINT_BUDGET_REQUIRED or
                    status == wire.STATUS_CHECKPOINT_CORRUPT or
                    status == wire.STATUS_CHECKPOINT_UNSUPPORTED or
                    status == wire.STATUS_CHECKPOINT_INCOMPATIBLE or
                    status == wire.STATUS_LOGICAL_SESSION_CONFLICT or
                    status == wire.STATUS_IMAGE_INPUT_UNSUPPORTED)
                    try std.testing.expectEqual(lifecycle.CheckpointFailureReason.dependency_contract, failure.reason)
                else
                    try std.testing.expect(failure.reason == .out_of_memory or failure.reason == .core_error);
                try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
            },
            .success => return error.TestUnexpectedResult,
        }
    }
}

test "checkpoint describe has an independent conservative status disposition" {
    const cases = [_]struct {
        status: u32,
        expected: lifecycle.CheckpointFailureReason,
        state: lifecycle.SessionState,
    }{
        .{ .status = wire.STATUS_INVALID_ARGUMENT, .expected = .invalid_argument, .state = .idle },
        .{ .status = wire.STATUS_RESOURCE_LIMIT, .expected = .resource_limit, .state = .idle },
        .{ .status = wire.STATUS_BUSY, .expected = .busy, .state = .idle },
        .{ .status = wire.STATUS_OUT_OF_MEMORY, .expected = .out_of_memory, .state = .poisoned },
        .{ .status = wire.STATUS_CORE_ERROR, .expected = .core_error, .state = .poisoned },
        .{ .status = wire.STATUS_CHECKPOINT_BUDGET_REQUIRED, .expected = .dependency_contract, .state = .poisoned },
    };
    for (cases) |case| {
        fake_core.reset();
        fake_core.forceNextCheckpointDescribeStatus(case.status);
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        defer closeSession(session, .session_close) catch unreachable;
        var collector = CheckpointCollector{};
        var outcome = try session.exportCheckpoint(
            checkpoint_test_limits,
            collector.sink(),
            0,
            0,
            "fixture-model",
        );
        defer outcome.deinit();
        switch (outcome) {
            .failure => |failure| try std.testing.expectEqual(case.expected, failure.reason),
            .success => return error.TestUnexpectedResult,
        }
        try std.testing.expectEqual(case.state, session.snapshot().state);
    }
}

test "checkpoint malformed results and sink fatal are dependency contract failures" {
    const cases = [_]enum { result, description, sink_fatal, sink_missing }{
        .result,
        .description,
        .sink_fatal,
        .sink_missing,
    };
    for (cases) |case| {
        fake_core.reset();
        switch (case) {
            .result => fake_core.makeNextCheckpointResultMalformed(),
            .description => fake_core.makeNextCheckpointDescriptionMalformed(),
            .sink_fatal => {},
            .sink_missing => fake_core.forceNextCheckpointExportStatus(
                wire.STATUS_CHECKPOINT_IO,
            ),
        }
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        defer closeSession(session, .session_close) catch unreachable;
        var collector = CheckpointCollector{
            .result = if (case == .sink_fatal) .contract_failed else .ok,
        };
        var outcome = try session.exportCheckpoint(
            checkpoint_test_limits,
            collector.sink(),
            0,
            0,
            "fixture-model",
        );
        defer outcome.deinit();
        switch (outcome) {
            .failure => |failure| try std.testing.expectEqual(
                lifecycle.CheckpointFailureReason.dependency_contract,
                failure.reason,
            ),
            .success => return error.TestUnexpectedResult,
        }
        try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    }
}

test "run epilogue waits for an active Core callback before poisoning" {
    fake_core.reset();
    var signal = CallbackSignal{};
    fake_core.setCallbackSignal(&signal);
    defer fake_core.setCallbackSignal(null);
    fake_core.setNextPlan(.ui_callback_outlives_run);
    const runtime = try createTestComposition(.{
        .worker_count = 1,
        .queue_capacity = 1,
        .max_sessions = 1,
        .event_ready_notifier = .{
            .context = &signal,
            .notify_fn = CallbackSignal.notify,
        },
    });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    const run_id = try submitSession(session, "wait for callback quiescence");
    try session.waitRun(run_id);
    signal.waitUntilFinished();
    var terminal = takeTestTerminal(session, run_id);
    defer terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), terminal.raw_status_code);
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .dependency_contract),
        terminal.failure,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try closeSession(session, .session_close);

    fake_core.lock();
    const destroys = fake_core.session_destroyed;
    const answered_callbacks = fake_core.ui_answered_callbacks;
    const fatal_callbacks = fake_core.ui_fatal_callbacks;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), destroys);
    try std.testing.expectEqual(@as(usize, 0), answered_callbacks);
    try std.testing.expectEqual(@as(usize, 1), fatal_callbacks);
}

test "concurrent close waits for retained Session references and destroys once" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    try std.testing.expect(session.retainReference());
    const first = try std.Thread.spawn(.{}, closeOnThread, .{session});
    try session.waitForState(.closing);
    const second = try std.Thread.spawn(.{}, closeOnThread, .{session});

    fake_core.lock();
    const destroys_while_retained = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), destroys_while_retained);
    session.releaseReference();
    first.join();
    second.join();
    fake_core.lock();
    const final_destroy_count = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), final_destroy_count);
}

test "Runtime destroy while a Session is live returns busy without consuming ownership" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    var diagnostic_buffer = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
    try std.testing.expectEqual(
        wire.STATUS_BUSY,
        runtimeDestroy(runtime.runtime, &diagnostic_buffer),
    );
    bufferRelease(&diagnostic_buffer);
    try closeSession(session, .session_close);
    try shutdownTestComposition(runtime);

    fake_core.lock();
    const busy_attempts = fake_core.runtime_destroy_busy_attempts;
    const runtime_destroyed = fake_core.runtime_destroyed;
    const releases = fake_core.buffer_releases;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), busy_attempts);
    try std.testing.expectEqual(@as(usize, 1), runtime_destroyed);
    try std.testing.expectEqual(@as(usize, 1), releases);
}

test "Session and Runtime destroy failures are explicit and retryable" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 2 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);
    fake_core.failNextSessionDestroy();
    try std.testing.expectError(error.SessionDestroyFailed, closeSession(session, .session_close));
    try std.testing.expectEqual(lifecycle.SessionState.closing, session.snapshot().state);
    try closeSession(session, .session_close);

    const contract_session = try openSession(runtime);
    fake_core.forceNextSessionDestroyStatus(wire.STATUS_STALE_COMPACT);
    try std.testing.expectError(
        error.SessionDestroyFailed,
        closeSession(contract_session, .session_close),
    );
    try std.testing.expectEqual(
        lifecycle.SessionState.closing,
        contract_session.snapshot().state,
    );
    try closeSession(contract_session, .session_close);

    fake_core.failNextRuntimeDestroy();
    try std.testing.expectError(error.RuntimeDestroyFailed, shutdownTestComposition(runtime));
    try shutdownTestComposition(runtime);
    fake_core.lock();
    const releases = fake_core.buffer_releases;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 3), releases);
}

test "Core Session creation failure releases diagnostics and leaves capacity reusable" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    fake_core.failNextSessionCreate();
    try std.testing.expectError(error.CoreCallFailed, openSession(runtime));
    const session = try openSession(runtime);
    try closeSession(session, .session_close);
    fake_core.lock();
    const releases = fake_core.buffer_releases;
    const creates = fake_core.session_created;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), creates);
    try std.testing.expectEqual(@as(usize, 1), releases);
}

test "Session create preserves typed MCP rejections and fails closed for other statuses" {
    for ([_]struct { status: u32, failure: anyerror, malformed_handle: bool = false }{
        .{ .status = wire.STATUS_MCP_NOT_REFRESHED, .failure = error.McpNotRefreshed },
        .{ .status = wire.STATUS_INVALID_MCP_SELECTION, .failure = error.InvalidMcpSelection },
        .{ .status = wire.STATUS_INVALID_MCP_SELECTION, .failure = error.CoreCallFailed, .malformed_handle = true },
        .{ .status = wire.STATUS_CORE_ERROR, .failure = error.CoreCallFailed },
        .{ .status = 0xffffffff, .failure = error.CoreCallFailed },
    }) |case| {
        fake_core.reset();
        const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
        defer {
            shutdownTestComposition(runtime) catch unreachable;
            deinitTestComposition(runtime);
        }
        fake_core.forced_session_create_status = case.status;
        fake_core.malformed_session_create_handle = case.malformed_handle;
        try std.testing.expectError(case.failure, openSession(runtime));
        const session = try openSession(runtime);
        try closeSession(session, .session_close);
        try std.testing.expectEqual(@as(usize, 1), fake_core.session_created);
        try std.testing.expectEqual(@as(usize, 1), fake_core.buffer_releases);
    }
}

test "closed Session storage is reused only after explicit Runtime release" {
    fake_core.reset();
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const first = try openSession(runtime);
    try std.testing.expectError(error.SessionNotClosed, runtime.releaseClosedSession(first));
    try closeSession(first, .session_close);
    try std.testing.expectError(error.SessionCapacity, openSession(runtime));
    try runtime.releaseClosedSession(first);

    const second = try openSession(runtime);
    try closeSession(second, .session_close);
}

test "abort stale and too-late statuses remain observable without losing diagnostics" {
    fake_core.reset();
    fake_core.setNextPlan(.controlled);
    const runtime = try createTestComposition(.{ .worker_count = 1, .queue_capacity = 1, .max_sessions = 1 });
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    const session = try openSession(runtime);

    const first = try submitSession(session, "too late");
    fake_core.waitRunEntered();
    try std.testing.expectError(error.NoSuchRun, cancelSession(session, first + 1, .user_cancel));
    fake_core.forceNextAbortStatus(wire.STATUS_TOO_LATE);
    try cancelSession(session, first, .user_cancel);
    try cancelSession(session, first, .user_cancel);
    fake_core.releaseControlled();
    try session.waitRun(first);
    var first_terminal = takeTestTerminal(session, first);
    defer first_terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_TOO_LATE), first_terminal.raw_abort_status_code);

    fake_core.rearmControlled();
    const second = try submitSession(session, "stale");
    fake_core.waitRunEntered();
    fake_core.forceNextAbortStatus(wire.STATUS_STALE_RUN);
    try cancelSession(session, second, .user_cancel);
    try cancelSession(session, second, .user_cancel);
    fake_core.releaseControlled();
    try session.waitRun(second);
    var second_terminal = takeTestTerminal(session, second);
    defer second_terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_STALE_RUN), second_terminal.raw_abort_status_code);

    fake_core.rearmControlled();
    const third = try submitSession(session, "timeout");
    fake_core.waitRunEntered();
    try cancelSession(session, third, .timeout);
    try session.waitRun(third);
    var timeout_terminal = takeTestTerminal(session, third);
    defer timeout_terminal.deinit();
    try std.testing.expectEqual(@as(?u32, wire.STATUS_OK), timeout_terminal.raw_abort_status_code);
    try std.testing.expectEqual(
        lifecycle.TerminationSignal{ .interrupted = .timeout },
        timeout_terminal.termination_signal.?,
    );

    fake_core.rearmControlled();
    const fourth = try submitSession(session, "wrong operation status");
    fake_core.waitRunEntered();
    fake_core.forceNextAbortStatus(wire.STATUS_STALE_COMPACT);
    try cancelSession(session, fourth, .user_cancel);
    fake_core.releaseControlled();
    try session.waitRun(fourth);
    var contract_terminal = takeTestTerminal(session, fourth);
    defer contract_terminal.deinit();
    try std.testing.expectEqual(
        @as(?u32, wire.STATUS_STALE_COMPACT),
        contract_terminal.raw_abort_status_code,
    );
    try std.testing.expectEqual(
        @as(?lifecycle.TerminalFailure, .dependency_contract),
        contract_terminal.failure,
    );
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
    try closeSession(session, .session_close);

    fake_core.lock();
    const releases = fake_core.buffer_releases;
    const abort_calls = fake_core.abort_calls;
    const last_abort_reason = fake_core.last_abort_reason;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 3), releases);
    try std.testing.expectEqual(@as(usize, 4), abort_calls);
    try std.testing.expectEqual(@as(?u32, wire.ABORT_USER_REQUEST), last_abort_reason);
}

test "Agent Runtime initialization OOM fails before acquiring the Runtime" {
    fake_core.reset();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 3 });
    try std.testing.expectError(error.OutOfMemory, lifecycle.Runtime.initWithApi(
        std.testing.io,
        failing.allocator(),
        &fake_api,
        .{ .max_sessions = 1 },
    ));
    try std.testing.expect(failing.has_induced_failure);
    fake_core.lock();
    const runtime_created = fake_core.runtime_created;
    const runtime_destroyed = fake_core.runtime_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 0), runtime_created);
    try std.testing.expectEqual(@as(usize, 0), runtime_destroyed);
}

test "Session creation OOM leaves Runtime reusable and credential process-only" {
    fake_core.reset();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    const executor = try product_control_executor.Executor.create(
        std.testing.io,
        std.testing.allocator,
        .{ .worker_count = 1, .queue_capacity = 1 },
    );
    var executor_registered = false;
    errdefer if (!executor_registered) executor.deinit();
    const runtime = try lifecycle.Runtime.initWithApi(
        std.testing.io,
        failing.allocator(),
        &fake_api,
        .{ .max_sessions = 1 },
    );
    try registerTestComposition(runtime, executor);
    executor_registered = true;
    defer {
        shutdownTestComposition(runtime) catch unreachable;
        deinitTestComposition(runtime);
    }
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, openSession(runtime));
    try std.testing.expect(failing.has_induced_failure);
    failing.fail_index = std.math.maxInt(usize);
    const session = try openSession(runtime);
    const snapshot = session.snapshot();
    const expected_workspace = if (std.fs.path.sep == '\\') "C:\\tmp\\metawork-gate2" else "/tmp/metawork-gate2";
    try std.testing.expectEqualStrings(expected_workspace, snapshot.workspace_root);
    try std.testing.expect(fake_core.credential_seen);
    try closeSession(session, .session_close);
}

fn expectMetaWorkProfile(profile: fixture.FakePromptProfile) !void {
    // Identity replacements first, then the host additions: the download
    // constraints on Windows builds, then the global instructions guidance and
    // the result guidance and progress replacement on every build.
    const downloads: usize = if (builtin.target.os.tag == .windows) 1 else 0;
    try std.testing.expectEqual(@as(usize, 2) + downloads + 4, profile.count);
    try std.testing.expectEqualStrings("metacodes:identity", profile.sectionId(0));
    try std.testing.expectEqualStrings("metacodes:subagent", profile.sectionId(1));
    for (0..2) |i| {
        const text = profile.sectionText(i);
        try std.testing.expectEqual(wire.PROMPT_OP_REPLACE, profile.ops[i]);
        try std.testing.expectEqual(@as(i64, 0), profile.orders[i]);
        try std.testing.expect(std.mem.indexOf(u8, text, "MetaWork") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "Metask AgentCore") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "不主动介绍底层执行内核、模型名称或模型厂商") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "仅在用户明确询问相关技术信息时") != null);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    }
    if (downloads != 0) {
        // The Windows download constraints: an ADD placed between the kernel's
        // using-tools (1000) and tone (2000) sections, not a kernel replacement.
        const text = profile.sectionText(2);
        try std.testing.expectEqualStrings("host:windows-downloads", profile.sectionId(2));
        try std.testing.expectEqual(wire.PROMPT_OP_ADD, profile.ops[2]);
        try std.testing.expectEqual(@as(i64, 1100), profile.orders[2]);
        try std.testing.expect(std.mem.indexOf(u8, text, "curl.exe") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "-UseBasicParsing") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "--data-binary @<file>") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "WebFetch") == null);
    }
    // The global instructions guidance: an ADD after the download constraints,
    // on every platform.
    const instructions = 2 + downloads;
    try std.testing.expectEqualStrings("host:global-instructions", profile.sectionId(instructions));
    try std.testing.expectEqual(wire.PROMPT_OP_ADD, profile.ops[instructions]);
    try std.testing.expectEqual(@as(i64, 1150), profile.orders[instructions]);
    try std.testing.expect(std.mem.indexOf(u8, profile.sectionText(instructions), "~/.metawork/AGENTS.md") != null);
    // The file delivery and final reply guidance are shared by every platform.
    const outputs = instructions + 1;
    const progress = outputs + 2;
    try std.testing.expectEqualStrings("metacodes:progress", profile.sectionId(progress));
    try std.testing.expectEqual(wire.PROMPT_OP_REPLACE, profile.ops[progress]);
    try std.testing.expectEqual(@as(i64, 0), profile.orders[progress]);
    try std.testing.expect(std.mem.startsWith(u8, profile.sectionText(progress), "# Keeping the user informed"));
    try std.testing.expectEqualStrings("host:final-reply", profile.sectionId(outputs + 1));
    try std.testing.expectEqualStrings("host:outputs", profile.sectionId(outputs));
    try std.testing.expectEqual(wire.PROMPT_OP_ADD, profile.ops[outputs]);
    try std.testing.expectEqual(@as(i64, 1200), profile.orders[outputs]);
    try std.testing.expect(std.mem.indexOf(u8, profile.sectionText(outputs), "PresentFiles") != null);
}

test "Agent identity survives borrowed create input and updates old or equal restore profiles" {
    for ([_]bool{ false, true }) |matching| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(3);
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const fresh = try openSession(runtime);
        const raw: *fixture.FakeSession = @ptrCast(@alignCast(fresh.raw.?));
        const expected = raw.prompt_profile;
        try expectMetaWorkProfile(expected);
        try closeSession(fresh, .session_close);
        try runtime.releaseClosedSession(fresh);
        if (matching) fake_core.restored_prompt_profile = expected;
        var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
        const restored = try runtime.restoreSessionRoute(restoreOptions(source.source(), "000000000000000000000002", 0, 0));
        const restored_raw: *fixture.FakeSession = @ptrCast(@alignCast(restored.session.raw.?));
        try std.testing.expect(std.meta.eql(expected, restored_raw.prompt_profile));
        try std.testing.expectEqual(@as(usize, 1), fake_core.prompt_updates);
        try std.testing.expectEqual(@as(usize, if (matching) 0 else 1), fake_core.prompt_changes);
    }
}

test "identity update refusal and malformed results never publish a usable restore" {
    const cases = [_]struct { status: ?u32 = null, malformed: bool = false, cleanup_fails: bool = false, expected: anyerror }{
        .{ .status = wire.STATUS_INVALID_ARGUMENT, .expected = error.RestoreFailed },
        .{ .status = wire.STATUS_RESOURCE_LIMIT, .expected = error.RestoreFailed },
        .{ .status = wire.STATUS_CHECKPOINT_BUDGET_REQUIRED, .expected = error.RestoreFailed },
        .{ .status = 0xffff, .expected = error.RestoreContractFailed },
        .{ .status = wire.STATUS_STALE_RUN, .expected = error.RestoreContractFailed },
        .{ .malformed = true, .expected = error.RestoreContractFailed },
        .{ .status = wire.STATUS_RESOURCE_LIMIT, .cleanup_fails = true, .expected = error.RestoreContractFailed },
    };
    for (cases) |case| {
        fake_core.reset();
        fake_core.setCheckpointGeneration(3);
        fake_core.forced_prompt_status = case.status;
        fake_core.malformed_prompt_diagnostic = case.malformed;
        if (case.cleanup_fails) fake_core.forceNextSessionDestroyStatus(wire.STATUS_BUSY);
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
        try std.testing.expectError(case.expected, runtime.restoreSessionRoute(restoreOptions(source.source(), "000000000000000000000001", 0, 0)));
        try std.testing.expectEqual(@as(usize, 0), runtime.active_restore_calls);
        try std.testing.expect(!runtime.session_reservations[0]);
        try std.testing.expectEqual(@as(usize, 0), fake_core.prompt_changes);
        if (case.cleanup_fails) {
            try std.testing.expectEqual(lifecycle.SessionState.poisoned, runtime.sessions[0].?.snapshot().state);
            try std.testing.expectError(error.SessionCapacity, openSession(runtime));
        } else {
            try std.testing.expect(runtime.sessions[0] == null);
            try std.testing.expectEqual(@as(usize, 1), fake_core.session_destroyed);
            _ = try openSession(runtime);
        }
        try runtime.shutdown();
        try std.testing.expectEqual(fake_core.session_created, fake_core.session_destroyed);
    }
}

test "idle permission mode mutation validates authority and preserves same-mode generation" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const noop = try session.updatePermissionMode(.default, .default);
    try std.testing.expect(!noop.changed);
    try std.testing.expectEqual(@as(u64, 1), noop.policy_generation);
    const changed = try session.updatePermissionMode(.default, .full_access);
    try std.testing.expect(changed.changed);
    try std.testing.expectEqual(@as(u64, 2), changed.policy_generation);
    var captured = try session.captureRestoreInputs();
    defer captured.deinit() catch unreachable;
    try std.testing.expectEqual(lifecycle.PermissionMode.full_access, captured.permission_mode);
    const restored = try session.updatePermissionMode(.full_access, .accept_edits);
    try std.testing.expectEqual(@as(u64, 3), restored.policy_generation);
}

test "permission mode mutation rejects queued work and mismatched authority" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const id = try session.prepareRun(.{ .text = "hold admission" });
    try std.testing.expectError(error.SessionNotIdle, session.updatePermissionMode(.default, .full_access));
    try session.cancelPreparedRun(id);
    try std.testing.expectError(error.PermissionModeUpdateFailed, session.updatePermissionMode(.accept_edits, .full_access));
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, session.snapshot().state);
}

test "permission mode failures preserve authority or close admission without reverse mutation" {
    const cases = [_]struct { status: u32, expected: anyerror, poisoned: bool = false }{
        .{ .status = wire.STATUS_BUSY, .expected = error.SessionNotIdle },
        .{ .status = wire.STATUS_INVALID_ARGUMENT, .expected = error.PermissionModeUpdateFailed },
        .{ .status = wire.STATUS_OUT_OF_MEMORY, .expected = error.PermissionModeUpdateFailed },
        .{ .status = wire.STATUS_RESOURCE_LIMIT, .expected = error.PermissionModeUpdateFailed },
        .{ .status = wire.STATUS_CHECKPOINT_BUDGET_REQUIRED, .expected = error.PermissionModeBudgetRequired },
        .{ .status = wire.STATUS_INVALID_STATE, .expected = error.PermissionModeUpdateFailed, .poisoned = true },
        .{ .status = wire.STATUS_CORE_ERROR, .expected = error.PermissionModeUpdateFailed, .poisoned = true },
        .{ .status = wire.STATUS_STALE_RUN, .expected = error.PermissionModeUpdateFailed, .poisoned = true },
        .{ .status = 0xffff, .expected = error.PermissionModeUpdateFailed, .poisoned = true },
    };
    for (cases) |case| {
        fake_core.reset();
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const raw: *fixture.FakeSession = @ptrCast(@alignCast(session.raw.?));
        raw.lock();
        raw.permission_session_granted = true;
        raw.forced_permission_mode_status = case.status;
        raw.unlock();
        try std.testing.expectError(case.expected, session.updatePermissionMode(.default, .full_access));
        try std.testing.expectEqual(@as(lifecycle.SessionState, if (case.poisoned) .poisoned else .idle), session.snapshot().state);
        raw.lock();
        const mode = raw.permission_mode_code;
        const generation = raw.policy_generation;
        const grant = raw.permission_session_granted;
        const consumed = raw.forced_permission_mode_status == null;
        raw.unlock();
        try std.testing.expectEqual(wire.PERMISSION_DEFAULT, mode);
        try std.testing.expectEqual(@as(u64, 1), generation);
        try std.testing.expect(grant and consumed);
        if (case.poisoned) {
            try std.testing.expectError(error.SessionPoisoned, session.updatePermissionMode(.default, .default));
        } else {
            const unchanged = try session.updatePermissionMode(.default, .default);
            try std.testing.expect(!unchanged.changed);
            try std.testing.expectEqual(@as(u64, 1), unchanged.policy_generation);
            const changed = try session.updatePermissionMode(.default, .full_access);
            try std.testing.expect(changed.changed);
            try std.testing.expectEqual(@as(u64, 2), changed.policy_generation);
        }
    }
}

test "canonical AgentCore loads the built-in office Skill and binds its policy to a Session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, "home", std.testing.allocator);
    defer std.testing.allocator.free(home);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, "workspace", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const builtin_root = try std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, "src/product/skill/builtin", std.testing.allocator);
    defer std.testing.allocator.free(builtin_root);
    const runtime = try lifecycle.Runtime.init(std.testing.io, std.testing.allocator, .{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    var acquired = try runtime.querySkillCatalog(.{
        .canonical_user_home = home,
        .target = .{ .workspace = .{ .canonical_root = root, .epoch = "office" } },
        .additional_sources = &.{.{ .canonical_root = builtin_root, .scope = .user, .source_instance_id = "office-test" }},
    });
    defer acquired.projection.deinit();
    defer runtime.releaseSkillCatalog(acquired.lease) catch unreachable;
    try std.testing.expectEqual(lifecycle.CatalogHealth.healthy, acquired.projection.health);
    try std.testing.expectEqual(@as(usize, 1), acquired.projection.skills.len);
    var ids: [1][]const u8 = undefined;
    for (acquired.projection.skills, 0..) |skill, index| {
        try std.testing.expectEqualStrings("office", skill.invocation_name);
        try std.testing.expectEqualStrings("office-test", skill.source_instance_id);
        try std.testing.expectEqual(lifecycle.CatalogSourceScope.user, skill.source_scope);
        ids[index] = skill.skill_id;
    }
    const session = try runtime.createSession(.{
        .task_id = test_task_id,
        .binding_epoch = test_binding_epoch,
        .model_binding = fixtureModelBinding(.anthropic_messages),
        .permission_mode = .default,
        .shell_policy = .unrestricted,
        .workspace = .{ .canonical_root = root, .trust = .explicitly_trusted },
        .canonical_user_home = home,
        .workspace_epoch = "office",
        .skill_catalog = acquired.lease,
        .skill_policy = .{ .granted_skill_ids = &ids },
    });
    defer session.close(.session_close) catch unreachable;
    try session.refreshSkillCatalog(acquired.lease, .{ .granted_skill_ids = &ids });
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
}

test "MCP retirement rechecks shared members after each released list" {
    for ([_]bool{ false, true }) |connection_busy| {
        fake_core.reset();
        const runtime = try createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        var transport: McpFixtureTransport = .{};
        var owner = lifecycle.McpTransportOwner.init(transport.descriptor(), McpFixtureTransport.deinit);
        var source = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 1, &.{.{
            .id = "shared",
            .namespace = "shared",
            .transport_owner = &owner,
            .transport = .stdio,
            .client_name = "MetaWork",
            .client_version = "test",
            .timeout_ms = 100,
            .configuration_fingerprint = @splat(1),
        }});
        defer source.deinit();
        const first = try source.take();
        const second = try @TypeOf(first).compose(std.testing.allocator, &first, null, &.{"shared"});
        const adapter = &first.members[0].adapter;
        const descriptor = first.descriptors[0].connector;
        if (connection_busy) adapter.active_connections.store(1, .release) else descriptor.retain_connector.?(descriptor.ctx);
        var held = true;
        defer if (held) {
            if (connection_busy) adapter.active_connections.store(0, .release) else descriptor.release_connector.?(descriptor.ctx);
        };
        // Both are individually droppable while they share ownership. Dropping
        // one changes the safety condition for dropping the remaining list.
        try std.testing.expect(first.isQuiescent());
        try std.testing.expect(second.isQuiescent());
        try runtime.retired_mcp_servers.append(std.testing.allocator, first);
        try runtime.retired_mcp_servers.append(std.testing.allocator, second);
        var empty = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 2, &.{});
        defer empty.deinit();
        try std.testing.expectEqual(.applied, try runtime.applyMcpConfiguration(&empty));
        var retained_members: usize = 0;
        for (runtime.retired_mcp_servers.items) |list| retained_members += list.members.len;
        try std.testing.expectEqual(@as(usize, 1), retained_members);
        try std.testing.expectEqual(@as(usize, 0), transport.deinits);
        if (connection_busy) adapter.active_connections.store(0, .release) else descriptor.release_connector.?(descriptor.ctx);
        held = false;
        var next = try lifecycle.McpRuntimeInput.init(std.testing.allocator, 3, &.{});
        defer next.deinit();
        try std.testing.expectEqual(.applied, try runtime.applyMcpConfiguration(&next));
        try std.testing.expectEqual(@as(usize, 1), transport.deinits);
    }
}

fn runFixtureTurn(session: *lifecycle.Session, prompt: []const u8) !void {
    const id = try session.prepareRun(.{ .text = prompt });
    var run = try session.beginRun(id);
    var terminal = run.execute();
    run.deinit();
    terminal.deinit();
}

test "idle rewind names a recorded position and keeps every refusal apart" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    try std.testing.expectEqual(
        lifecycle.ConversationBounds{ .message_count = 0, .compact_boundary = 0 },
        try session.conversationBounds(),
    );

    // Positions are recorded the way Product records them: the count read
    // before the input is submitted, plus one. Never counted from our own Run
    // list, which has no entry for a reply, a tool result or runtime text.
    const first_position = (try session.conversationBounds()).message_count + 1;
    try runFixtureTurn(session, "first turn");
    const second_position = (try session.conversationBounds()).message_count + 1;
    try runFixtureTurn(session, "second turn");
    try std.testing.expectEqual(@as(u64, 1), first_position);
    try std.testing.expectEqual(@as(u64, 3), second_position);
    const two_turns = try session.conversationBounds();
    try std.testing.expectEqual(@as(u64, 4), two_turns.message_count);

    // The position a Run whose input never reached Core would carry: the
    // Conversation already ends there, so Core is not called at all.
    try std.testing.expectEqual(
        lifecycle.RewindOutcome.unchanged,
        try session.rewindToUserMessage(two_turns.message_count + 1),
    );
    const host_refusals = [_]struct { position: u64, refusal: lifecycle.RewindRefusal }{
        .{ .position = 0, .refusal = .invalid_position },
        .{ .position = 6, .refusal = .out_of_range },
    };
    for (host_refusals) |case| {
        const outcome = try session.rewindToUserMessage(case.position);
        try std.testing.expectEqual(case.refusal, outcome.refused.refusal);
        try std.testing.expectEqual(.host, outcome.refused.source);
    }
    // Every refusal so far was decided here, against the describe this Session
    // had just taken.
    try std.testing.expectEqual(@as(usize, 0), fake_core.rewind_calls);
    try std.testing.expectEqual(two_turns, try session.conversationBounds());

    // An assistant reply position. Product records user positions only, so
    // this can only mean our own mapping is wrong, and it stays its own code
    // instead of becoming an unsupported operation.
    const mapping_bug = try session.rewindToUserMessage(2);
    try std.testing.expectEqual(lifecycle.RewindRefusal.not_user_message, mapping_bug.refused.refusal);
    try std.testing.expectEqual(.core, mapping_bug.refused.source);
    try std.testing.expectEqual(@as(usize, 1), fake_core.rewind_calls);
    try std.testing.expectEqual(two_turns, try session.conversationBounds());

    // The real thing: the second turn's recorded position drops that turn and
    // leaves the one before it standing. No generation moves with it.
    try std.testing.expectEqual(
        lifecycle.RewindOutcome{ .rewound = .unkept },
        try session.rewindToUserMessage(second_position),
    );
    const rewound = try session.conversationBounds();
    try std.testing.expectEqual(@as(u64, 2), rewound.message_count);
    try std.testing.expectEqual(@as(u64, 0), rewound.compact_boundary);
    const authority = try session.updatePermissionMode(.default, .default);
    try std.testing.expectEqual(@as(u64, 1), authority.policy_generation);

    // The rerun takes the dropped turn's place.
    try runFixtureTurn(session, "edited second turn");
    try std.testing.expectEqual(@as(u64, 4), (try session.conversationBounds()).message_count);
}

test "a rewind says whether the shorter Conversation reached the disk" {
    for ([_]struct { transcript: []const u8, saved: lifecycle.RewindSaved }{
        .{ .transcript = "{\"persisting\":true,\"last_outcome\":\"written\",\"last_error\":null}", .saved = .written },
        // Saved, though its title and the like were not.
        .{ .transcript = "{\"persisting\":true,\"last_outcome\":\"written\",\"last_error\":\"disk_full\"}", .saved = .written },
        .{ .transcript = "{\"persisting\":true,\"last_outcome\":\"failed\",\"last_error\":\"disk_full\"}", .saved = .unwritten },
        .{ .transcript = "{\"persisting\":true,\"last_outcome\":\"none\",\"last_error\":null}", .saved = .unwritten },
        .{ .transcript = "{\"persisting\":false,\"last_outcome\":\"none\",\"last_error\":null}", .saved = .unkept },
        // Core said nothing that can be read: it is not known to be saved.
        .{ .transcript = "null", .saved = .unwritten },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.transcript});
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        try runFixtureTurn(session, "first turn");
        try runFixtureTurn(session, "second turn");
        fake_core.described_transcript = case.transcript;
        try std.testing.expectEqual(lifecycle.RewindOutcome{ .rewound = case.saved }, try session.rewindToUserMessage(3));
        try std.testing.expectEqual(@as(u64, 2), (try session.conversationBounds()).message_count);
        try std.testing.expectEqual(.idle, session.snapshot().state);
    }
}

test "a prepared Run can have the Conversation taken back for it, and is given up afterwards all the same" {
    // Whether the answer Core gave to the rewind can be read.
    for ([_]bool{ true, false }) |answered| {
        errdefer std.debug.print("answered: {}\n", .{answered});
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        try runFixtureTurn(session, "first turn");
        try runFixtureTurn(session, "second turn");
        try std.testing.expectError(error.NoSuchRun, session.rewindForPreparedRun(3, 3));
        const prepared = try session.prepareRun(.{ .text = "edited second turn" });
        try std.testing.expectError(error.NoSuchRun, session.rewindForPreparedRun(prepared + 1, 3));
        try std.testing.expectEqual(@as(usize, 0), fake_core.rewind_calls);
        if (!answered) fake_core.forceNextRewindStatus(wire.STATUS_CORE_ERROR);
        const outcome = session.rewindForPreparedRun(prepared, 3);
        if (answered)
            try std.testing.expectEqual(lifecycle.RewindOutcome{ .rewound = .unkept }, try outcome)
        else
            try std.testing.expectError(error.RewindFailed, outcome);
        try session.cancelPreparedRun(prepared);
        try std.testing.expectEqual(@as(lifecycle.SessionState, if (answered) .idle else .poisoned), session.snapshot().state);
        if (answered) try std.testing.expectEqual(@as(u64, 2), (try session.conversationBounds()).message_count);
    }
}

test "a compacted position is refused before Core is called, and a Run blocks a rewind" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    try runFixtureTurn(session, "first turn");
    try runFixtureTurn(session, "second turn");
    const compact_id = try session.prepareCompact();
    var compacted = try session.executePreparedCompact(compact_id);
    compacted.deinit();
    // Measured against the real Core: a compaction raises the boundary and
    // leaves message_count alone, which is what keeps a recorded position
    // valid for as long as its message stays above the boundary.
    const after_compact = try session.conversationBounds();
    try std.testing.expectEqual(@as(u64, 4), after_compact.message_count);
    try std.testing.expectEqual(@as(u64, 2), after_compact.compact_boundary);

    const compacted_position = try session.rewindToUserMessage(1);
    try std.testing.expectEqual(lifecycle.RewindRefusal.compacted, compacted_position.refused.refusal);
    try std.testing.expectEqual(.host, compacted_position.refused.source);
    try std.testing.expectEqual(@as(usize, 0), fake_core.rewind_calls);
    // A position above the boundary still names its own message.
    try std.testing.expectEqual(
        lifecycle.RewindOutcome{ .rewound = .unkept },
        try session.rewindToUserMessage(3),
    );
    try std.testing.expectEqual(@as(u64, 2), (try session.conversationBounds()).message_count);

    const prepared = try session.prepareRun(.{ .text = "hold admission" });
    try std.testing.expectError(error.SessionNotIdle, session.rewindToUserMessage(1));
    try std.testing.expectError(error.SessionNotIdle, session.conversationBounds());
    try session.cancelPreparedRun(prepared);
}

test "rewind failures stay typed and a disagreeing Core closes admission" {
    const cases = [_]struct {
        status: u32,
        expected: anyerror = error.RewindFailed,
        refusal: ?lifecycle.RewindRefusal = null,
        poisoned: bool = false,
    }{
        .{ .status = wire.STATUS_MESSAGE_POSITION_OUT_OF_RANGE, .refusal = .out_of_range },
        .{ .status = wire.STATUS_MESSAGE_POSITION_COMPACTED, .refusal = .compacted },
        .{ .status = wire.STATUS_NOT_USER_MESSAGE, .refusal = .not_user_message },
        .{ .status = wire.STATUS_BUSY, .expected = error.SessionNotIdle },
        .{ .status = wire.STATUS_INVALID_ARGUMENT },
        .{ .status = wire.STATUS_RESOURCE_LIMIT },
        .{ .status = wire.STATUS_OUT_OF_MEMORY },
        .{ .status = wire.STATUS_INVALID_STATE, .poisoned = true },
        .{ .status = wire.STATUS_CORE_ERROR, .poisoned = true },
        .{ .status = wire.STATUS_STALE_RUN, .poisoned = true },
        .{ .status = 0xffff, .poisoned = true },
    };
    for (cases) |case| {
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        try runFixtureTurn(session, "first turn");
        fake_core.forceNextRewindStatus(case.status);
        if (case.refusal) |refusal| {
            // Core refusing a position this Session had just admitted means
            // the two readings of one history disagree, which is a Host-side
            // defect however Core phrased it.
            const outcome = try session.rewindToUserMessage(1);
            try std.testing.expectEqual(refusal, outcome.refused.refusal);
            try std.testing.expectEqual(.core, outcome.refused.source);
        } else {
            try std.testing.expectError(case.expected, session.rewindToUserMessage(1));
        }
        try std.testing.expectEqual(
            @as(lifecycle.SessionState, if (case.poisoned) .poisoned else .idle),
            session.snapshot().state,
        );
        // A refusal changes nothing, so the position is still there.
        if (!case.poisoned)
            try std.testing.expectEqual(@as(u64, 2), (try session.conversationBounds()).message_count);
    }
}

const global_document: lifecycle.InstructionDocument = .{
    .path = "/home/user/.metawork/AGENTS.md",
    .text = "Global standing instruction.",
    .truncated = false,
};
const project_document: lifecycle.InstructionDocument = .{
    .path = "/work/repo/AGENTS.md",
    .text = "Project instruction.",
    .truncated = false,
};

fn rawSession(session: *lifecycle.Session) *fixture.FakeSession {
    return @ptrCast(@alignCast(session.raw.?));
}

test "idle instructions follow the base sections, replace each other and never touch a prepared Run" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const base = rawSession(session).prompt_profile;
    try expectMetaWorkProfile(base);

    try std.testing.expectEqual(
        lifecycle.InstructionsApplied{ .global = true, .project = true },
        try session.setInstructions(.{ .global = global_document, .project = project_document }),
    );
    const both = rawSession(session).prompt_profile;
    try std.testing.expectEqual(base.count + 2, both.count);
    // The base sections are untouched and still come first.
    for (0..base.count) |index| {
        try std.testing.expectEqualStrings(base.sectionId(index), both.sectionId(index));
        try std.testing.expectEqualStrings(base.sectionText(index), both.sectionText(index));
    }
    const global = both.find("host:user-instructions-global").?;
    const project = both.find("host:user-instructions-project").?;
    try std.testing.expectEqual(base.count, global);
    try std.testing.expectEqual(base.count + 1, project);
    try std.testing.expectEqual(wire.PROMPT_OP_ADD, both.ops[global]);
    try std.testing.expectEqual(@as(i64, 10000), both.orders[global]);
    try std.testing.expectEqual(@as(i64, 10100), both.orders[project]);
    try std.testing.expect(std.mem.indexOf(u8, both.sectionText(global), "Source: /home/user/.metawork/AGENTS.md\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, both.sectionText(global), global_document.text));
    try std.testing.expect(std.mem.indexOf(u8, both.sectionText(project), "Source: /work/repo/AGENTS.md\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, both.sectionText(project), project_document.text));
    try runFixtureTurn(session, "first turn with instructions");

    // A new set replaces the old one whole: a document left out loses its
    // section, and an empty set is the base profile again.
    _ = try session.setInstructions(.{ .global = global_document });
    const global_only = rawSession(session).prompt_profile;
    try std.testing.expectEqual(base.count + 1, global_only.count);
    try std.testing.expect(global_only.find("host:user-instructions-project") == null);
    try std.testing.expectEqual(lifecycle.InstructionsApplied{}, try session.setInstructions(.{}));
    try std.testing.expect(std.meta.eql(base, rawSession(session).prompt_profile));

    // A prepared Run is already on its way, so its profile stays.
    const updates = fake_core.prompt_updates;
    const prepared = try session.prepareRun(.{ .text = "hold admission" });
    try std.testing.expectError(error.SessionNotIdle, session.setInstructions(.{ .global = global_document }));
    try std.testing.expectEqual(updates, fake_core.prompt_updates);
    try session.cancelPreparedRun(prepared);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
}

test "a refused document is left out while the other one is installed" {
    const cases = [_]struct {
        marker: []const u8,
        offered: lifecycle.Instructions,
        applied: lifecycle.InstructionsApplied,
        calls: usize,
    }{
        // Only the project document is refused: both, then global alone.
        .{ .marker = "Project instruction.", .offered = .{ .global = global_document, .project = project_document }, .applied = .{ .global = true }, .calls = 2 },
        // Only the global document is refused: both, global alone, then project alone.
        .{ .marker = "Global standing instruction.", .offered = .{ .global = global_document, .project = project_document }, .applied = .{ .project = true }, .calls = 3 },
        // The only document offered is refused: it, then the base profile.
        .{ .marker = "Project instruction.", .offered = .{ .project = project_document }, .applied = .{}, .calls = 2 },
    };
    for (cases) |case| {
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        const base = rawSession(session).prompt_profile;
        fake_core.prompt_reject_marker = case.marker;
        const updates = fake_core.prompt_updates;
        try std.testing.expectEqual(case.applied, try session.setInstructions(case.offered));
        try std.testing.expectEqual(updates + case.calls, fake_core.prompt_updates);
        const installed = rawSession(session).prompt_profile;
        try std.testing.expectEqual(case.applied.global, installed.find("host:user-instructions-global") != null);
        try std.testing.expectEqual(case.applied.project, installed.find("host:user-instructions-project") != null);
        try std.testing.expectEqual(base.count + @intFromBool(case.applied.global) + @intFromBool(case.applied.project), installed.count);
        try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
        // The Session stays usable for the turn that follows.
        try runFixtureTurn(session, "turn after a refusal");
    }
}

test "the memory section sits before the user's instructions and is the first thing a refused profile drops" {
    const memory_text = "# Memory\n\nMEMORY-SECTION-MARKER";
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const base = rawSession(session).prompt_profile;
    try std.testing.expectEqual(
        lifecycle.InstructionsApplied{ .global = true, .project = true, .memory = true },
        try session.setInstructions(.{ .global = global_document, .project = project_document, .memory = memory_text }),
    );
    const all = rawSession(session).prompt_profile;
    try std.testing.expectEqual(base.count + 3, all.count);
    const memory = all.find("host:memory").?;
    try std.testing.expectEqual(wire.PROMPT_OP_ADD, all.ops[memory]);
    try std.testing.expectEqual(@as(i64, 9700), all.orders[memory]);
    try std.testing.expect(memory < all.find("host:user-instructions-global").?);
    try std.testing.expectEqualStrings(memory_text, all.sectionText(memory));

    // Refused with the section: the same documents without it, in one call more.
    fake_core.prompt_reject_marker = "MEMORY-SECTION-MARKER";
    const updates = fake_core.prompt_updates;
    try std.testing.expectEqual(
        lifecycle.InstructionsApplied{ .global = true, .project = true },
        try session.setInstructions(.{ .global = global_document, .project = project_document, .memory = memory_text }),
    );
    try std.testing.expectEqual(updates + 2, fake_core.prompt_updates);
    try std.testing.expect(rawSession(session).prompt_profile.find("host:memory") == null);
    fake_core.prompt_reject_marker = null;

    // A section the Agent would not offer Core is refused whole.
    for ([_][]const u8{ "", "nul\x00inside", "\xff\xfe" }) |bad|
        try std.testing.expectError(error.InvalidInstructions, session.setInstructions(.{ .memory = bad }));
    try runFixtureTurn(session, "turn after the memory section");
}

test "instruction failures keep the installed profile or close admission on Core's broken contract" {
    const cases = [_]struct {
        status: ?u32 = null,
        malformed: bool = false,
        marker: ?[]const u8 = null,
        expected: anyerror,
        poisoned: bool = false,
    }{
        .{ .status = wire.STATUS_BUSY, .expected = error.SessionNotIdle },
        .{ .status = wire.STATUS_OUT_OF_MEMORY, .expected = error.InstructionsUpdateFailed },
        .{ .status = wire.STATUS_INTERNAL_ERROR, .expected = error.InstructionsUpdateFailed },
        // A lost Session says so, apart from a refusal that left it usable.
        .{ .status = wire.STATUS_INVALID_STATE, .expected = error.SessionPoisoned, .poisoned = true },
        .{ .status = wire.STATUS_CORE_ERROR, .expected = error.SessionPoisoned, .poisoned = true },
        .{ .status = wire.STATUS_STALE_RUN, .expected = error.SessionPoisoned, .poisoned = true },
        .{ .status = 0xffff, .expected = error.SessionPoisoned, .poisoned = true },
        .{ .malformed = true, .expected = error.SessionPoisoned, .poisoned = true },
        // Core refusing the content of the base profile it accepted at
        // creation is its contract breaking, not the user's files.
        .{ .marker = "MetaWork", .expected = error.SessionPoisoned, .poisoned = true },
    };
    for (cases) |case| {
        fake_core.reset();
        const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
        defer {
            runtime.shutdown() catch unreachable;
            runtime.deinit();
        }
        const session = try openSession(runtime);
        _ = try session.setInstructions(.{ .global = global_document });
        const installed = rawSession(session).prompt_profile;
        fake_core.forced_prompt_status = case.status;
        fake_core.malformed_prompt_diagnostic = case.malformed;
        fake_core.prompt_reject_marker = case.marker;
        try std.testing.expectError(case.expected, session.setInstructions(.{ .global = global_document, .project = project_document }));
        try std.testing.expectEqual(
            @as(lifecycle.SessionState, if (case.poisoned) .poisoned else .idle),
            session.snapshot().state,
        );
        // Nothing Core refused replaced what it had.
        try std.testing.expect(std.meta.eql(installed, rawSession(session).prompt_profile));
    }
}

test "a budget refusal narrows the documents, and refusing all of them keeps the profile and the Session" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const base = rawSession(session).prompt_profile;
    var base_bytes: usize = 0;
    for (0..base.count) |index| base_bytes += base.sectionLen(index);
    // Measure what each document adds, then return to the base profile.
    _ = try session.setInstructions(.{ .global = global_document, .project = project_document });
    const measured = rawSession(session).prompt_profile;
    const global_bytes = measured.sectionLen(measured.find("host:user-instructions-global").?);
    try std.testing.expectEqual(lifecycle.InstructionsApplied{}, try session.setInstructions(.{}));

    // Room for the global document but not for both: the ladder steps down.
    fake_core.lock();
    fake_core.prompt_budget_bytes = base_bytes + global_bytes;
    fake_core.unlock();
    try std.testing.expectEqual(
        lifecycle.InstructionsApplied{ .global = true },
        try session.setInstructions(.{ .global = global_document, .project = project_document }),
    );
    const narrowed = rawSession(session).prompt_profile;
    try std.testing.expect(narrowed.find("host:user-instructions-project") == null);

    // No room even for the base profile: every step is refused, the profile
    // Core had stands and the Session stays usable.
    fake_core.lock();
    fake_core.prompt_budget_bytes = 0;
    fake_core.unlock();
    try std.testing.expectError(
        error.InstructionsUpdateFailed,
        session.setInstructions(.{ .global = global_document, .project = project_document }),
    );
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
    try std.testing.expect(std.meta.eql(narrowed, rawSession(session).prompt_profile));
    fake_core.lock();
    fake_core.prompt_budget_bytes = null;
    fake_core.unlock();
    try runFixtureTurn(session, "turn after a budget refusal");
}

test "malformed instruction documents are refused before Core is called" {
    fake_core.reset();
    const runtime = try fixture.createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const session = try openSession(runtime);
    const updates = fake_core.prompt_updates;
    const malformed = [_]lifecycle.InstructionDocument{
        .{ .path = "", .text = "text", .truncated = false },
        .{ .path = "/repo/AGENTS.md", .text = "", .truncated = false },
        .{ .path = "/repo/AGENTS.md", .text = "nul\x00byte", .truncated = false },
        .{ .path = "/repo/AGENTS.md", .text = "\xff", .truncated = false },
    };
    for (malformed) |document|
        try std.testing.expectError(error.InvalidInstructions, session.setInstructions(.{ .global = global_document, .project = document }));
    try std.testing.expectEqual(updates, fake_core.prompt_updates);
    try std.testing.expectEqual(lifecycle.SessionState.idle, session.snapshot().state);
}

test "restore installs the base profile whatever instructions the checkpoint froze" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const fresh = try openSession(runtime);
    const base = rawSession(fresh).prompt_profile;
    _ = try fresh.setInstructions(.{ .global = global_document, .project = project_document });
    // The checkpoint carries the profile in force when it was exported.
    fake_core.restored_prompt_profile = rawSession(fresh).prompt_profile;
    try closeSession(fresh, .session_close);
    try runtime.releaseClosedSession(fresh);
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    const restored = try runtime.restoreSessionRoute(restoreOptions(source.source(), "000000000000000000000002", 0, 0));
    // The caller supplies current instructions before the next Run; nothing
    // a checkpoint froze outlives the restore.
    try std.testing.expect(std.meta.eql(base, rawSession(restored.session).prompt_profile));
}

test "Session create and restore enforce stall_gate via set_run_policy" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }
    const fresh = try openSession(runtime);
    try std.testing.expectEqualStrings(
        "{\"stall_gate\":{\"mode\":\"enforce\"}}",
        rawSession(fresh).runPolicy().?,
    );
    fake_core.lock();
    const fresh_run_policy_updates = fake_core.run_policy_updates;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), fresh_run_policy_updates);

    try closeSession(fresh, .session_close);
    try runtime.releaseClosedSession(fresh);

    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    const restored = try runtime.restoreSessionRoute(restoreOptions(source.source(), "000000000000000000000002", 0, 0));
    try std.testing.expectEqualStrings(
        "{\"stall_gate\":{\"mode\":\"enforce\"}}",
        rawSession(restored.session).runPolicy().?,
    );
    fake_core.lock();
    const restored_run_policy_updates = fake_core.run_policy_updates;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 2), restored_run_policy_updates);
}

test "Session create and restore fail closed and destroy raw handle when set_run_policy fails" {
    fake_core.reset();
    fake_core.setCheckpointGeneration(3);
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }

    fake_core.forceNextRunPolicyStatus(wire.STATUS_CORE_ERROR);
    try std.testing.expectError(error.CoreCallFailed, openSession(runtime));
    fake_core.lock();
    const fresh_session_created = fake_core.session_created;
    const fresh_session_destroyed = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 1), fresh_session_created);
    try std.testing.expectEqual(@as(usize, 1), fresh_session_destroyed);

    fake_core.forceNextRunPolicyStatus(wire.STATUS_CORE_ERROR);
    var source = CheckpointRestoreSource{ .bytes = "fixture-checkpoint" };
    try std.testing.expectError(
        error.RestoreFailed,
        runtime.restoreSessionRoute(restoreOptions(source.source(), "000000000000000000000002", 0, 0)),
    );
    fake_core.lock();
    const restored_session_destroyed = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(@as(usize, 2), restored_session_destroyed);

    // Slot was cleanly freed and a subsequent Session succeeds.
    const fresh = try openSession(runtime);
    try std.testing.expectEqualStrings(
        "{\"stall_gate\":{\"mode\":\"enforce\"}}",
        rawSession(fresh).runPolicy().?,
    );
    try closeSession(fresh, .session_close);
    try runtime.releaseClosedSession(fresh);
}

test "Session create retains poisoned candidate when set_run_policy and destroy both fail" {
    fake_core.reset();
    const runtime = try createTestRuntime(.{ .max_sessions = 1 });
    defer {
        runtime.shutdown() catch unreachable;
        runtime.deinit();
    }

    fake_core.forceNextRunPolicyStatus(wire.STATUS_CORE_ERROR);
    fake_core.lock();
    fake_core.forced_session_destroy_status = wire.STATUS_CORE_ERROR;
    fake_core.unlock();
    try std.testing.expectError(error.CoreCallFailed, openSession(runtime));

    try std.testing.expect(runtime.sessions[0] != null);
    try std.testing.expectEqual(lifecycle.SessionState.poisoned, runtime.sessions[0].?.snapshot().state);
    try std.testing.expectError(error.SessionCapacity, openSession(runtime));

    try runtime.shutdown();
    fake_core.lock();
    const session_created = fake_core.session_created;
    const session_destroyed = fake_core.session_destroyed;
    fake_core.unlock();
    try std.testing.expectEqual(session_created, session_destroyed);
}
