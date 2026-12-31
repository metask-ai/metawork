//! Editing an earlier message still removes exactly that turn and the later
//! ones after the Conversation was compacted and restored from its checkpoint,
//! through canonical Core and Product Control against a local Anthropic
//! Messages provider. A restored Session numbers its messages afresh, so the
//! only evidence that counts is the request the model gets after the edit:
//! which turns it still carries. The size shown for the Conversation is held
//! here for the same reason: only canonical Core estimates one it restored.
//! So is what a Conversation too large for its model needs to go on: only
//! canonical Core decides that it does not fit.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const policy = task_api.testing.policy_module;
const options = @import("edit_after_restore_options");
const history_fixture = @import("history_schema_fixture");
const history_schema = history_fixture.schema;
const sqlite = @import("metawork_storage_sqlite");

const allocator = std.testing.allocator;
const io = std.testing.io;

/// Reported input usage against the 200k window of the fixture's model:
/// enough for Core to accept a manual compaction, or to compact by itself
/// before the next request.
const manual_compact_usage = 120_000;
const auto_compact_usage = 190_000;

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start() !Provider {
        var child = try std.process.spawn(io, .{
            .argv = &.{ options.node_path, options.fixture_path },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
            .create_no_window = true,
        });
        errdefer child.kill(io);
        var storage: [1024]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        if (try reader.interface.takeByte() != '\n') return error.InvalidFixtureHandshake;
        const ready = try std.json.parseFromSlice(struct { endpoint: []const u8 }, allocator, line, .{});
        defer ready.deinit();
        return .{ .child = child, .endpoint = try allocator.dupe(u8, ready.value.endpoint) };
    }

    const Report = struct { turns: []const u8, summaries: usize };

    fn ask(self: *Provider, command: []const u8) !std.json.Parsed(Report) {
        try self.child.stdin.?.writeStreamingAll(io, command);
        var storage: [1024]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        return std.json.parseFromSlice(Report, allocator, line, .{ .allocate = .alloc_always });
    }

    fn reportUsage(self: *Provider, tokens: u32) !void {
        var buffer: [32]u8 = undefined;
        var report = try self.ask(try std.fmt.bufPrint(&buffer, "usage {d}\n", .{tokens}));
        report.deinit();
    }

    /// The next turn makes `count` tool calls before it answers, and the
    /// reply with call `at` reports usage that makes Core compact by itself
    /// before the request after it.
    fn compactDuringNextTurn(self: *Provider, count: usize, at: usize) !void {
        var buffer: [64]u8 = undefined;
        var report = try self.ask(try std.fmt.bufPrint(&buffer, "steps {d} {d} {d}\n", .{ count, at, auto_compact_usage }));
        report.deinit();
    }

    /// The turns the request the model got last carried, and how many
    /// summaries Core has asked it for.
    fn expect(self: *Provider, turns: []const u8, summaries: usize) !void {
        var report = try self.ask("report\n");
        defer report.deinit();
        try std.testing.expectEqualStrings(turns, report.value.turns);
        try std.testing.expectEqual(summaries, report.value.summaries);
    }

    fn deinit(self: *Provider) void {
        self.child.kill(io);
        allocator.free(self.endpoint);
    }
};

const Vault = struct {
    key: [64]u8 = @splat(0),
    len: usize = 0,
    fn generate(_: *anyopaque, slot: *[f.models_ports.credential_slot_bytes]u8) anyerror!void {
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("3" ** 32));
    }
    fn store(context: *anyopaque, _: []const u8, value: []const u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        if (value.len > self.key.len) return error.CapacityReached;
        @memcpy(self.key[0..value.len], value);
        self.len = value.len;
    }
    fn get(context: *anyopaque, _: []const u8, output: []u8) anyerror!?[]const u8 {
        const self: *Vault = @ptrCast(@alignCast(context));
        if (self.len == 0) return null;
        @memcpy(output[0..self.len], self.key[0..self.len]);
        return output[0..self.len];
    }
    fn delete(context: *anyopaque, _: []const u8) anyerror!void {
        const self: *Vault = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, &self.key);
        self.len = 0;
    }
    fn capability(self: *Vault) f.models_ports.CredentialVault {
        return .{ .context = self, .generate_slot_fn = generate, .store_fn = store, .get_fn = get, .delete_fn = delete };
    }
};

fn configureProvider(control: *control_api.Runtime, endpoint: []const u8) !void {
    try std.testing.expect(control.createCustomProviderWithCredential("edit-after-restore-synthetic-key", .{
        .display_name = "Edit after restore local provider fixture",
        .protocol = .anthropic_messages,
        .normalized_base_url = endpoint,
    }).accepted);
    const created = control.modelsView().custom_providers[0];
    const id = try allocator.dupe(u8, created.id);
    defer allocator.free(id);
    const model = "claude-sonnet-4-20250514";
    try addModel(control, .{ .id = model });
    try std.testing.expect(control.custom_providers.rememberPreference(.{ .source_id = id, .model_id = model }).accepted);
}

/// Adds a model to the provider and has its connection tested, which is what
/// lets a Task choose it.
fn addModel(control: *control_api.Runtime, model: f.models_contract.CustomModelInput) !void {
    const created = control.modelsView().custom_providers[0];
    const id = try allocator.dupe(u8, created.id);
    defer allocator.free(id);
    try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = id,
        .expected_provider_revision = created.provider_revision,
        .expected_catalog_generation = created.catalog_generation,
        .model = model,
    } }).accepted);
    const configured = control.modelsView().custom_providers[0];
    const command: f.models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = id, .model_id = model.id },
        .expected_provider_revision = configured.provider_revision,
        .expected_source_generation = configured.source_generation,
        .expected_catalog_generation = configured.catalog_generation,
    };
    var candidate = switch (control.beginCustomProviderProbe(command)) {
        .ready => |value| value,
        .rejected => return error.FixtureProviderRejected,
    };
    candidate.deinit();
    try std.testing.expect(control.completeCustomModelTest(command, .connected).accepted);
}

const wide_model = "claude-wide-window-fixture";

/// A model of the same provider and connection with five times the window.
fn addWideModel(control: *control_api.Runtime) !void {
    try addModel(control, .{ .id = wide_model, .metadata = .{ .max_input_tokens = 1_000_000, .max_output_tokens = 32_000 } });
}

const Rig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    workspace: [:0]u8,
    home: [:0]u8,
    provider: Provider,
    vault: Vault = .{},
    host: Host = undefined,
    task_id: u64 = 0,

    /// Everything one launch of the app owns. A restart replaces all of it.
    const Host = struct {
        wakes: f.ControlWakes,
        runtime: *f.lifecycle.Runtime,
        history: task_api.history.FileStore,
        configuration: f.config_file.testing.Directory,
        typed_history: f.TypedHistory,
        checkpoints: task_api.checkpoint_store.FileStore,
        automatic_root: control_api.AutomaticWorkspaceRoot,
        control: control_api.Runtime,

        fn open(self: *Host, rig: *Rig) !void {
            self.wakes = .{};
            self.runtime = try f.lifecycle.Runtime.init(io, allocator, .{
                .max_sessions = 2,
                .event_ready_notifier = .{ .context = &self.wakes, .notify_fn = f.ControlWakes.eventReady },
            });
            errdefer {
                self.runtime.shutdown() catch unreachable;
                self.runtime.deinit();
            }
            const store = try std.fs.path.join(allocator, &.{ rig.root, "store" });
            defer allocator.free(store);
            self.history = try task_api.history.FileStore.init(io, store);
            errdefer self.history.deinit();
            const persisted = try self.history.loadAlloc(allocator);
            defer if (persisted) |bytes| allocator.free(bytes);
            self.typed_history = .{ .file_store = &self.history, .fixture_restore = persisted };
            errdefer self.typed_history.deinit();
            self.checkpoints = try task_api.checkpoint_store.FileStore.init(io, store);
            errdefer self.checkpoints.deinit();
            const automatic = try std.fs.path.join(allocator, &.{ rig.root, "automatic" });
            defer allocator.free(automatic);
            self.automatic_root = try control_api.AutomaticWorkspaceRoot.open(io, allocator, automatic);
            errdefer self.automatic_root.deinit();
            var configuration = f.productControlConfiguration();
            configuration.change_notifier = .{ .context = &self.wakes, .wake = f.ControlWakes.changed };
            configuration.directories.canonical_user_home = rig.home;
            configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
            configuration.task_persistence = self.typed_history.capability();
            configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
            self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
                .worker_count = 1,
                .queue_capacity = 2,
                .max_tasks = 2,
                .max_runs_per_task = 32,
            }, configuration);
            errdefer self.control.deinit();
            self.typed_history.fixture_restore = null;
            self.configuration = .at(store);
            try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), rig.vault.capability());
        }

        fn close(self: *Host) void {
            self.control.stopCustomProviders();
            self.control.shutdownExecutor();
            self.control.deinit();
            self.automatic_root.deinit();
            self.checkpoints.deinit();
            self.typed_history.deinit();
            self.history.deinit();
            self.runtime.shutdown() catch unreachable;
            self.runtime.deinit();
        }
    };

    fn init(self: *Rig) !void {
        return self.initWith(.{});
    }

    fn initWith(self: *Rig, models: struct { wide: bool = false }) !void {
        self.vault = .{};
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for ([_][]const u8{ "home", "workspace", "automatic", "store" }) |name| try self.tmp.dir.createDirPath(io, name);
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.workspace = try self.tmp.dir.realPathFileAlloc(io, "workspace", allocator);
        errdefer allocator.free(self.workspace);
        self.home = try self.tmp.dir.realPathFileAlloc(io, "home", allocator);
        errdefer allocator.free(self.home);
        self.provider = try Provider.start();
        errdefer self.provider.deinit();
        try self.host.open(self);
        errdefer self.host.close();
        try configureProvider(&self.host.control, self.provider.endpoint);
        if (models.wide) try addWideModel(&self.host.control);
        self.task_id = try self.host.control.createTask(.{
            .workspace_root = self.workspace,
            .trust = .explicitly_trusted,
            .approval_mode = .full_access,
        }, try control_api.TestSupport.fixtureModelSelection(&self.host.control));
    }

    fn deinit(self: *Rig) void {
        self.host.close();
        std.crypto.secureZero(u8, &self.vault.key);
        self.provider.deinit();
        allocator.free(self.home);
        allocator.free(self.workspace);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn task(self: *Rig) *state.Task {
        return self.host.control.testTask(self.task_id).?;
    }

    fn step(self: *Rig) !void {
        try self.host.control.drainAgentEvents();
        self.host.control.syncLifecycle();
    }

    fn idle(self: *Rig) bool {
        const live = self.task();
        return live.runtime.active_operation == .none and !live.runtime.worker_leases.hasLive() and
            self.host.control.task_runtime.inputAction(self.task_id) == .none;
    }

    fn settle(self: *Rig, run_id: u64) !*state.RunRecord {
        var settled = self.host.wakes.begin();
        while (true) : (try settled.next()) {
            try self.step();
            const run = state.findRun(self.task().durable.runs, run_id).?;
            if (state.productTerminalFacts(run) != null and run.coverage != .pending and self.idle()) return run;
        }
    }

    fn latestRunId(self: *Rig) u64 {
        var latest: u64 = 0;
        for (self.task().durable.runs) |entry| if (entry) |run| {
            latest = @max(latest, run.id);
        };
        return latest;
    }

    /// Sends one turn and answers its Run.
    fn say(self: *Rig, text: []const u8) !u64 {
        const before = self.latestRunId();
        try self.send(text, before);
        return self.nextRun(before);
    }

    fn send(self: *Rig, text: []const u8, before: u64) !void {
        var operation: [32]u8 = undefined;
        const sent = try self.host.control.sendInput(
            try std.fmt.bufPrint(&operation, "send-{d}", .{before}),
            self.task_id,
            .{ .text = text },
        );
        try std.testing.expectEqual(.accepted, sent.outcome);
    }

    /// Sends one turn the model has no room for and answers its Run.
    fn sayTooMuch(self: *Rig, text: []const u8) !u64 {
        const before = self.latestRunId();
        try self.send(text, before);
        const run = try self.endedRun(before);
        const facts = state.productTerminalFacts(run).?;
        try std.testing.expectEqual(task_api.RunOutcome.failed, facts.outcome);
        try std.testing.expectEqual(.provider_failure, facts.cause.?);
        try std.testing.expectEqual(.context_window, run.terminal_payload.model_error.?.detail.category);
        return run.id;
    }

    fn chooseModel(self: *Rig, model_id: []const u8) !void {
        const control = &self.host.control;
        const provider = control.modelsView().custom_providers[0];
        _ = try control.selectTaskModel(self.task_id, .{
            .expected_selection_revision = if (self.task().durable.model_intent) |intent| intent.revision else 0,
            .target = .{ .source_id = provider.id, .model_id = model_id },
            .expected_source_generation = provider.source_generation,
            .expected_catalog_generation = provider.catalog_generation,
        });
    }

    fn compactedByItself(self: *Rig, run_id: u64) bool {
        return state.findRun(self.task().durable.runs, run_id).?.context_compacted;
    }

    fn sayFrom(self: *Rig, first: usize, runs: []u64) !void {
        for (runs, first..) |*run, number| {
            var text: [8]u8 = undefined;
            run.* = try self.say(try std.fmt.bufPrint(&text, "Turn {d:0>2}", .{number}));
        }
    }

    /// Replaces one earlier turn by an edited message and answers its Run.
    fn edit(self: *Rig, run_id: u64, text: []const u8) !u64 {
        var operation: [32]u8 = undefined;
        const before = self.latestRunId();
        const edited = try self.host.control.editTaskInput(
            try std.fmt.bufPrint(&operation, "edit-{d}", .{before}),
            self.task_id,
            run_id,
            .{ .text = text },
        );
        try std.testing.expectEqual(.accepted, edited.outcome);
        return self.nextRun(before);
    }

    fn nextRun(self: *Rig, before: u64) !u64 {
        const run = try self.endedRun(before);
        try std.testing.expectEqual(task_api.RunOutcome.completed, state.productTerminalFacts(run).?.outcome);
        return run.id;
    }

    fn endedRun(self: *Rig, before: u64) !*state.RunRecord {
        var started = self.host.wakes.begin();
        while (true) : (try started.next()) {
            try self.step();
            if (self.latestRunId() != before) break;
            for (self.task().input_submissions.items) |record| if (record.state == .failed) {
                std.debug.print("message refused: {any}\n", .{record.reason});
                return error.MessageRefused;
            };
        }
        return self.settle(self.latestRunId());
    }

    fn compact(self: *Rig) !void {
        const live = self.task();
        _ = try self.host.control.compactTaskAtBinding(self.task_id, live.durable.binding_epoch);
        try self.untilIdle();
    }

    fn untilIdle(self: *Rig) !void {
        var settled = self.host.wakes.begin();
        while (true) : (try settled.next()) {
            try self.step();
            if (self.idle() and self.task().approval_change == null) return;
        }
    }

    /// The Session goes while the app keeps running, as an idle one that is
    /// released or one whose process was lost.
    fn release(self: *Rig) !void {
        try std.testing.expect(try control_api.TestSupport.retryTaskSessionClose(&self.host.control, self.task_id));
        var detached = self.host.wakes.begin();
        while (true) : (try detached.next()) {
            try self.step();
            if (self.task().runtime.attachment == .detached and self.task().runtime.close_thread == null) return;
        }
    }

    fn restart(self: *Rig) !void {
        self.host.close();
        try self.host.open(self);
    }

    /// Closes the app, has the history written the way the last build before
    /// migration 32 wrote it, and opens it with this one. Positions recorded
    /// after a restore were Core's own there, and an edit still `waiting`
    /// names the position it was accepted with.
    fn upgrade(self: *Rig, waiting: ?struct { run_id: u64, text: []const u8 }) !void {
        const numbering: struct { offset: u64, count: u64 } = if (self.task().runtime.attached()) |attachment|
            .{ .offset = attachment.binding.numbering.offset, .count = attachment.binding.numbering.message_count }
        else
            .{ .offset = 0, .count = 0 };
        self.host.close();
        {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const limits = control_api.persistenceLimits(.{}, 16);
            const store = try std.fs.path.join(a, &.{ self.root, "store" });
            var file = try task_api.history.FileStore.init(io, store);
            defer file.deinit();
            var saved = try task_api.history.decodeRecovering(allocator, (try file.loadAlloc(a)).?, limits);
            defer saved.deinit();
            const old = &saved.value.tasks[0];
            for (old.runs) |*run| if (run.conversation_position) |*position| {
                if (position.* > numbering.count) position.* -= numbering.offset;
            };
            if (waiting) |old_edit| {
                const position = for (old.runs) |run| {
                    if (run.id == old_edit.run_id) break run.conversation_position.?;
                } else unreachable;
                var input = old.runs[0].input;
                input.text = old_edit.text;
                old.input_submissions = try a.dupe(task_api.history.InputSubmissionWire, &.{.{
                    .submission = .{ .operation_id = "edit-before-upgrade", .presentation_state = "anchored", .presentation_order = old.next_presentation_order.? },
                    .input = input,
                    .state = "waiting",
                    .rewind_to_position = position,
                }});
                old.next_presentation_order.? += 1;
            }
            const path = try std.fs.path.join(a, &.{ self.root, "history.db" });
            {
                const before = try sqlite.Database.create(io, allocator, .{ .file = path }, history_schema.migrations[0..31]);
                defer before.destroy() catch unreachable;
                try history_fixture.insertAtVersion(a, before.capability(), saved.value, 31);
            }
            const after = try sqlite.Database.create(io, allocator, .{ .file = path }, history_schema.migrations);
            defer after.destroy() catch unreachable;
            const upgraded = try history_schema.codec.load(a, allocator, after.capability(), history_fixture.limits);
            const bytes = try task_api.history.encodeAlloc(a, upgraded, .{}, limits);
            try std.testing.expectEqual(.committed, file.commitConfirmed(allocator, bytes));
        }
        try self.host.open(self);
    }

    /// Closes the app, has the history say of `run_id`, whose message AgentCore
    /// left out, what a build said that took it for a turn of the Conversation:
    /// that the last checkpoint is of that Run and has it.
    fn countAsTurn(self: *Rig, run_id: u64) !void {
        self.host.close();
        {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const limits = control_api.persistenceLimits(.{}, 16);
            const store = try std.fs.path.join(a, &.{ self.root, "store" });
            var file = try task_api.history.FileStore.init(io, store);
            defer file.deinit();
            var saved = try task_api.history.decodeRecovering(allocator, (try file.loadAlloc(a)).?, limits);
            defer saved.deinit();
            const old = &saved.value.tasks[0];
            for (old.runs) |*run| {
                if (run.id == run_id) run.coverage = "covered";
            }
            const checkpoint = &old.checkpoint.?;
            // AgentCore itself named that Run at the export.
            try std.testing.expectEqual(run_id, checkpoint.session.told.?.last_run_id);
            checkpoint.session.last_run_id = run_id;
            checkpoint.session.told = null;
            checkpoint.anchor.terminal = .{ .kind = "run", .id = run_id };
            const bytes = try task_api.history.encodeAlloc(a, saved.value, .{}, limits);
            try std.testing.expectEqual(.committed, file.commitConfirmed(allocator, bytes));
        }
        try self.host.open(self);
    }

    fn editable(self: *Rig, run_id: u64) bool {
        _ = self.host.control.taskEditablePosition(self.task_id, run_id) catch return false;
        return true;
    }
};

test "an edit after an automatic compaction and a released Session removes that turn and the later ones" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [8]u64 = undefined;
    try rig.sayFrom(1, runs[0..6]);
    // The seventh reply reports the usage, so Core compacts by itself between
    // the eighth message and its request, and keeps the last ten of the
    // fifteen messages there are by then: an odd number goes, so a position
    // taken for the restored Session's own would name another message.
    try rig.provider.reportUsage(auto_compact_usage);
    runs[6] = try rig.say("Turn 07");
    try rig.provider.reportUsage(1);
    runs[7] = try rig.say("Turn 08");
    try rig.provider.expect("Turn 04,Turn 05,Turn 06,Turn 07,Turn 08", 1);
    // The turn Core compacted in says so, and no other does.
    for (runs, 0..) |run, index| try std.testing.expectEqual(index == 7, rig.compactedByItself(run));

    try rig.release();
    _ = try rig.edit(runs[5], "Edited 06");
    try rig.provider.expect("Turn 04,Turn 05,Edited 06", 1);
    // Summarized away is gone for good; the oldest turn that was kept is not.
    try std.testing.expect(!rig.editable(runs[2]));
    try std.testing.expect(rig.editable(runs[3]));
}

test "a compaction in the middle of a long turn leaves edits exact after a restart" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [6]u64 = undefined;
    try rig.sayFrom(1, &runs);
    // Core compacts between two steps of the seventh turn, whose own message
    // is among the ten kept. The turn works on for longer than that many
    // messages, so the count alone would not give the compaction away.
    try rig.provider.compactDuringNextTurn(6, 4);
    const long = try rig.say("Turn 07");
    try rig.provider.expect("Turn 07", 1);
    try rig.restart();
    try std.testing.expect(rig.compactedByItself(long));
    for (runs) |run| try std.testing.expect(!rig.editable(run) and !rig.compactedByItself(run));
    _ = try rig.edit(long, "Edited 07");
    try rig.provider.expect("Edited 07", 1);

    // This time the turn outgrows what is kept, so its own message goes too.
    try rig.provider.compactDuringNextTurn(8, 7);
    const outgrown = try rig.say("Turn 08");
    try rig.provider.expect("", 2);
    try rig.restart();
    try std.testing.expect(!rig.editable(outgrown));
    const ninth = try rig.say("Turn 09");
    _ = try rig.say("Turn 10");
    try std.testing.expect(!rig.editable(outgrown));
    _ = try rig.edit(ninth, "Edited 09");
    try rig.provider.expect("Edited 09", 2);
}

test "edits stay exact across a second compaction and every restart after it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var first: [8]u64 = undefined;
    try rig.sayFrom(1, first[0..7]);
    try rig.provider.reportUsage(manual_compact_usage);
    first[7] = try rig.say("Turn 08");
    try rig.provider.reportUsage(1);
    try rig.compact();
    try rig.restart();
    const sixth = try rig.edit(first[5], "Edited 06");
    try rig.provider.expect("Turn 04,Turn 05,Edited 06", 1);

    var second: [4]u64 = undefined;
    try rig.sayFrom(9, second[0..3]);
    try rig.provider.reportUsage(manual_compact_usage);
    second[3] = try rig.say("Turn 12");
    try rig.provider.reportUsage(1);
    try rig.compact();
    try rig.restart();
    const tenth = try rig.edit(second[1], "Edited 10");
    try rig.provider.expect("Edited 06,Turn 09,Edited 10", 2);
    try std.testing.expect(!rig.editable(first[4]));
    try std.testing.expect(rig.editable(sixth));

    // Nothing was compacted since, and the Session is a restored one again.
    try rig.restart();
    try std.testing.expect(rig.editable(tenth));
    _ = try rig.edit(second[0], "Edited 09");
    try rig.provider.expect("Edited 06,Edited 09", 2);
}

test "a Conversation its model has no room for goes on with a larger model, and loses nothing" {
    // The larger model was there when the Session was made, so only its model
    // changes; or it was added since, so the Session is saved and reopened;
    // or the Session is gone by the time it is chosen.
    for ([_]enum { in_place, reopened, restored }{ .in_place, .reopened, .restored }) |way| {
        errdefer std.debug.print("way: {t}\n", .{way});
        var rig: Rig = undefined;
        try rig.initWith(.{ .wide = way != .reopened });
        defer rig.deinit();
        _ = try rig.say("Turn 01");
        try rig.provider.reportUsage(auto_compact_usage);
        _ = try rig.say("Turn 02");
        // Core never compacts the latest ten messages, so there is nothing to
        // drop: neither the next message nor a compaction makes room.
        const refused = try rig.sayTooMuch("Turn 03");
        try rig.compact();
        const compacted = rig.task().durable.compacts[0].?;
        try std.testing.expectEqual(.no_change, state.compactProjectionFacts(&compacted).phase);
        try std.testing.expect(!rig.compactedByItself(refused));
        try rig.provider.expect("Turn 01,Turn 02", 0);

        if (way == .reopened) try addWideModel(&rig.host.control);
        if (way == .restored) try rig.release();
        const route = rig.task().runtime.routeId();
        try rig.chooseModel(wide_model);
        _ = try rig.say("Turn 04");
        try rig.provider.expect("Turn 01,Turn 02,Turn 03,Turn 04", 0);
        try std.testing.expectEqualStrings(wide_model, rig.task().durable.execution_model);
        try std.testing.expectEqual(way == .in_place, rig.task().runtime.routeId() == route);
        _ = try rig.say("Turn 05");
        try rig.provider.expect("Turn 01,Turn 02,Turn 03,Turn 04,Turn 05", 0);
    }
}

test "a message its model cannot take is not sent, and can be made shorter" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const control = &rig.host.control;
    const narrow_model = "claude-narrow-window-fixture";
    try addModel(control, .{ .id = narrow_model, .metadata = .{ .max_input_tokens = 60_000, .max_output_tokens = 4_096 } });
    try rig.chooseModel(narrow_model);
    _ = try rig.say("Turn 01");
    const unsent = try rig.sayTooMuch("Turn 02 " ++ "h" ** (200 * 1024));
    try std.testing.expectEqual(0, state.findRun(rig.task().durable.runs, unsent).?.terminal_payload.model_error.?.detail.attempts);
    try rig.provider.expect("Turn 01", 0);
    // Core counts the Run, and the next checkpoint is held against that.
    const route = rig.task().runtime.routeId();
    _ = try control.setApprovalMode(rig.task_id, .manual, rig.task().durable.binding_epoch, rig.task().durable.approval_revision);
    try rig.untilIdle();
    try std.testing.expect(rig.task().durable.checkpoint.?.anchor.terminal == .approval);
    try std.testing.expectEqual(route, rig.task().runtime.routeId());
    // The model never saw the message, so there is nothing to continue.
    try std.testing.expectEqual(policy.RecoveryDecision.none, policy.recoveryDecision(rig.task(), state.findRun(rig.task().durable.runs, unsent).?, .{ .accepts_input = true }));
    // The next message takes the same place. Editing that one leaves this one.
    _ = try rig.edit(try rig.say("Turn 03"), "Edited 03");
    try rig.provider.expect("Turn 01,Edited 03", 0);
    try rig.restart();
    try std.testing.expect(policy.runProjected(rig.task(), state.findRun(rig.task().durable.runs, unsent).?));
    _ = try rig.edit(unsent, "Edited 02");
    try rig.provider.expect("Turn 01,Edited 02", 0);
}

test "a checkpoint that counts a message AgentCore left out as a turn still opens the Conversation, and edits in it stay exact" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const control = &rig.host.control;
    const narrow_model = "claude-narrow-window-fixture";
    try addModel(control, .{ .id = narrow_model, .metadata = .{ .max_input_tokens = 60_000, .max_output_tokens = 4_096 } });
    try rig.chooseModel(narrow_model);
    _ = try rig.say("Turn 01");
    const unsent = try rig.sayTooMuch("Turn 02 " ++ "h" ** (200 * 1024));
    _ = try control.setApprovalMode(rig.task_id, .manual, rig.task().durable.binding_epoch, rig.task().durable.approval_revision);
    try rig.untilIdle();
    try rig.countAsTurn(unsent);
    try std.testing.expectEqual(.covered, state.findRun(rig.task().durable.runs, unsent).?.coverage);

    const third = try rig.say("Turn 03");
    try rig.provider.expect("Turn 01,Turn 03", 0);
    // Both have the same place, and only the later one is replaced.
    _ = try rig.edit(third, "Edited 03");
    try rig.provider.expect("Turn 01,Edited 03", 0);
    try std.testing.expect(policy.runProjected(rig.task(), state.findRun(rig.task().durable.runs, unsent).?));
    try rig.restart();
    _ = try rig.edit(unsent, "Edited 02");
    try rig.provider.expect("Turn 01,Edited 02", 0);
}

test "a turn goes on when Core compacts by itself and cannot make the summary" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [6]u64 = undefined;
    try rig.sayFrom(1, &runs);
    try rig.provider.reportUsage(auto_compact_usage);
    _ = try rig.say("Turn 07");
    try rig.provider.reportUsage(1);
    var refused = try rig.provider.ask("refuse summaries\n");
    refused.deinit();
    try std.testing.expect(rig.compactedByItself(try rig.say("Turn 08")));
    _ = try rig.say("Turn 09");
}

/// Nothing sent before the upgrade offers an edit, before its Conversation is
/// restored or after, and what is sent after it is edited exactly.
fn expectUpgraded(rig: *Rig, before: []const u64, kept: []const u8, summaries: usize) !void {
    var request: [128]u8 = undefined;
    for (before) |run| try std.testing.expect(!rig.editable(run));
    const first = try rig.say("Turn 21");
    try rig.provider.expect(try std.fmt.bufPrint(&request, "{s}Turn 21", .{kept}), summaries);
    _ = try rig.say("Turn 22");
    for (before) |run| try std.testing.expect(!rig.editable(run));
    const edited = try rig.edit(first, "Edited 21");
    try rig.provider.expect(try std.fmt.bufPrint(&request, "{s}Edited 21", .{kept}), summaries);
    try rig.restart();
    _ = try rig.edit(edited, "Edited 23");
    try rig.provider.expect(try std.fmt.bufPrint(&request, "{s}Edited 23", .{kept}), summaries);
}

test "an upgraded Task that was never compacted edits only what is sent from then on" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [4]u64 = undefined;
    try rig.sayFrom(1, runs[0..3]);
    // The turn this replaces keeps saying so without its position.
    runs[3] = try rig.edit(runs[2], "Edited 03");
    try rig.upgrade(.{ .run_id = runs[1], .text = "Edited 02" });
    try expectUpgraded(&rig, &runs, "Turn 01,Turn 02,Edited 03,", 0);
    try std.testing.expectEqual(runs[3], state.findRun(rig.task().durable.runs, runs[2]).?.superseded_by_run_id);
    // The edit that was waiting neither rewound anything nor was sent. Its
    // text is in the record, as that of any message a restart interrupts.
    const waiting = rig.task().input_submissions.items[0];
    try std.testing.expectEqualStrings("edit-before-upgrade", waiting.submission.operationId());
    try std.testing.expectEqual(.interrupted, waiting.state);
    try std.testing.expect(waiting.payload == null and waiting.edited_run_id == null);
    try std.testing.expectEqualStrings("Edited 02", waiting.input.text.value);
}

test "an upgraded Task that was compacted by hand edits only what is sent from then on" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [9]u64 = undefined;
    try rig.sayFrom(1, runs[0..7]);
    try rig.provider.reportUsage(manual_compact_usage);
    runs[7] = try rig.say("Turn 08");
    try rig.provider.reportUsage(1);
    try rig.compact();
    runs[8] = try rig.say("Turn 09");
    try std.testing.expect(rig.task().durable.compact_boundary != 0);
    try rig.upgrade(null);
    try std.testing.expectEqual(0, rig.task().durable.compact_boundary);
    try expectUpgraded(&rig, &runs, "Turn 04,Turn 05,Turn 06,Turn 07,Turn 08,Turn 09,", 1);
}

test "an upgraded Task that compacted by itself and went on after a restart edits only what is sent from then on" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [9]u64 = undefined;
    try rig.sayFrom(1, runs[0..6]);
    try rig.provider.compactDuringNextTurn(6, 4);
    runs[6] = try rig.say("Turn 07");
    try rig.restart();
    // The history holds two numberings now and nothing that says so.
    try rig.sayFrom(8, runs[7..]);
    try rig.upgrade(null);
    try expectUpgraded(&rig, &runs, "Turn 07,Turn 08,Turn 09,", 1);
}

test "an edit after a restart removes that turn from a Conversation that was never compacted" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    var runs: [3]u64 = undefined;
    try rig.sayFrom(1, &runs);
    try rig.restart();
    _ = try rig.edit(runs[1], "Edited 02");
    try rig.provider.expect("Turn 01,Edited 02", 0);
    try std.testing.expect(rig.editable(runs[0]));
}

test "the size shown for a Conversation is the one its model reported, however often it is restored" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    try rig.provider.reportUsage(50_000);
    _ = try rig.say("Turn 01");
    const measured = policy.contextUsage(rig.task()).?;
    try std.testing.expect(measured.used_tokens >= 50_000);
    try std.testing.expectEqual(200_000, measured.window_tokens);

    for ([_]*const fn (*Rig) anyerror!void{ Rig.release, Rig.restart }) |lose| {
        try lose(&rig);
        try std.testing.expectEqual(measured, policy.contextUsage(rig.task()).?);
        // Restored, and saved again before the model answers: Core puts it at
        // a few hundred tokens until then.
        const control = &rig.host.control;
        _ = try control.restoreTaskConversation(rig.task_id, rig.task().durable.binding_epoch);
        try rig.untilIdle();
        try std.testing.expect(rig.task().runtime.attachment == .attached);
        const mode: control_api.ApprovalMode = if (rig.task().durable.permission_profile == .full_access) .manual else .full_access;
        _ = try control.setApprovalMode(rig.task_id, mode, rig.task().durable.binding_epoch, rig.task().durable.approval_revision);
        try rig.untilIdle();
        try std.testing.expect(rig.task().durable.checkpoint.?.anchor.terminal == .approval);
        try std.testing.expectEqual(measured, policy.contextUsage(rig.task()).?);
        try lose(&rig);
        try std.testing.expectEqual(measured, policy.contextUsage(rig.task()).?);
        _ = try rig.say("Turn 02");
        try std.testing.expectEqual(measured, policy.contextUsage(rig.task()).?);
    }

    // The history an older build left says nothing of the size.
    try rig.upgrade(null);
    try std.testing.expect(rig.task().durable.checkpoint != null);
    try std.testing.expect(policy.contextUsage(rig.task()) == null);
    _ = try rig.say("Turn 04");
    try std.testing.expectEqual(measured, policy.contextUsage(rig.task()).?);
}
