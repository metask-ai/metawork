//! What AgentCore keeps of a Task's long results goes with the Task, and
//! another Task still reads its own: canonical Core, Product Control and
//! Application's cleaner against a local Anthropic Messages provider. Only
//! Core decides where a long result is kept and under which name, so the
//! directory the cleaner deletes is checked against the one Core made, and
//! what is left is checked by having Core read it back.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const storage_cleanup = @import("app_storage_cleanup");
const options = @import("deleted_task_output_options");

const allocator = std.testing.allocator;
const io = std.testing.io;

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

    /// Whether the last tool result had the middle of `name`'s long output.
    fn gotMiddleOf(self: *Provider, name: []const u8) !bool {
        try self.child.stdin.?.writeStreamingAll(io, name);
        try self.child.stdin.?.writeStreamingAll(io, "\n");
        var storage: [8192]u8 = undefined;
        var reader = self.child.stdout.?.readerStreaming(io, &storage);
        const line = try reader.interface.takeDelimiterExclusive('\n');
        const report = try std.json.parseFromSlice(struct { middle: bool, result: []const u8 }, allocator, line, .{});
        defer report.deinit();
        if (!report.value.middle) std.debug.print("last tool result: {s}\n", .{report.value.result});
        return report.value.middle;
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
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("4" ** 32));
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
    try std.testing.expect(control.createCustomProviderWithCredential("deleted-task-synthetic-key", .{
        .display_name = "Deleted Task local provider fixture",
        .protocol = .anthropic_messages,
        .normalized_base_url = endpoint,
    }).accepted);
    const created = control.modelsView().custom_providers[0];
    const id = try allocator.dupe(u8, created.id);
    defer allocator.free(id);
    const model = "claude-sonnet-4-20250514";
    try std.testing.expect(control.submitCustomProviderCommand(.{ .add_custom_model = .{
        .source_id = id,
        .expected_provider_revision = created.provider_revision,
        .expected_catalog_generation = created.catalog_generation,
        .model = .{ .id = model },
    } }).accepted);
    const configured = control.modelsView().custom_providers[0];
    const command: f.models_contract.CustomModelTestCommand = .{
        .model = .{ .source_id = id, .model_id = model },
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
    try std.testing.expect(control.custom_providers.rememberPreference(.{ .source_id = id, .model_id = model }).accepted);
}

const Rig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    home: [:0]u8,
    provider: Provider,
    vault: Vault = .{},
    host: Host = undefined,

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
        cleaner: storage_cleanup.Cleaner,

        fn open(self: *Host, rig: *Rig, state_directory: []const u8) !void {
            self.wakes = .{};
            self.runtime = try f.lifecycle.Runtime.init(io, allocator, .{
                .max_sessions = 3,
                .state_dir = state_directory,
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
                .queue_capacity = 3,
                .max_tasks = 3,
                .max_runs_per_task = 8,
            }, configuration);
            errdefer self.control.deinit();
            self.typed_history.fixture_restore = null;
            // As App.start does, before any Session opens.
            self.cleaner = .{
                .allocator = allocator,
                .io = io,
                .log_sink = null,
                .places = .{ .agentcore = state_directory, .workspaces = null, .retired = &.{} },
            };
            const keeps = (try self.control.cleanupKeeps(allocator)).?;
            defer keeps.deinit(allocator);
            self.cleaner.start(keeps);
            self.control.setCleanupPort(self.cleaner.port());
            self.configuration = .at(store);
            try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), rig.vault.capability());
        }

        fn close(self: *Host) void {
            self.control.setCleanupPort(null);
            self.cleaner.shutdown();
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

    fn create(self: *Rig) !u64 {
        const workspace = try std.fs.path.join(allocator, &.{ self.root, "workspace" });
        defer allocator.free(workspace);
        return self.host.control.createTask(.{
            .workspace_root = workspace,
            .trust = .explicitly_trusted,
            .approval_mode = .full_access,
        }, try control_api.TestSupport.fixtureModelSelection(&self.host.control));
    }

    fn step(self: *Rig) !void {
        try self.host.control.drainAgentEvents();
        self.host.control.syncLifecycle();
    }

    /// Sends one turn, answers its Run and waits for its checkpoint.
    fn say(self: *Rig, task_id: u64, text: []const u8) !void {
        const before = latestRun(self.host.control.testTask(task_id).?);
        var operation: [48]u8 = undefined;
        const sent = try self.host.control.sendInput(try std.fmt.bufPrint(&operation, "send-{d}-{d}", .{ task_id, before }), task_id, .{ .text = text });
        try std.testing.expectEqual(.accepted, sent.outcome);
        var settled = self.host.wakes.begin();
        while (true) : (try settled.next()) {
            try self.step();
            const task = self.host.control.testTask(task_id).?;
            const run_id = latestRun(task);
            if (run_id == before) continue;
            const run = state.findRun(task.durable.runs, run_id).?;
            const facts = state.productTerminalFacts(run) orelse continue;
            if (run.coverage == .pending or task.runtime.active_operation != .none or task.runtime.worker_leases.hasLive()) continue;
            return std.testing.expectEqual(task_api.RunOutcome.completed, facts.outcome);
        }
    }

    fn latestRun(task: *const state.Task) u64 {
        var latest: u64 = 0;
        for (task.durable.runs) |entry| if (entry) |run| {
            latest = @max(latest, run.id);
        };
        return latest;
    }

    fn delete(self: *Rig, task_id: u64) !void {
        var gone = self.host.wakes.begin();
        try self.host.control.deleteTask(task_id);
        while (true) : (try gone.next()) {
            try self.step();
            if (!self.host.control.draftsTaskExists(task_id)) return;
        }
    }

    /// Where Core keeps the Task's long results, by the id its checkpoint names.
    fn resultsDirectory(self: *Rig, task_id: u64) ![]u8 {
        const id = self.host.control.testTask(task_id).?.durable.checkpoint.?.session.logical_session_id;
        try std.testing.expect(task_api.parseSessionId(id) != null);
        return std.fs.path.join(allocator, &.{ self.root, "agentcore", "agentcore", "sessions", id });
    }

    fn untilGone(path: []const u8) !void {
        const began = std.Io.Timestamp.now(io, .awake);
        while (std.Io.Dir.accessAbsolute(io, path, .{})) |_| {
            if (began.durationTo(.now(io, .awake)).toMilliseconds() > 10_000) return error.LongResultsKept;
            try io.sleep(.fromMilliseconds(5), .awake);
        } else |err| if (err != error.FileNotFound) return err;
    }
};

/// A home that holds an earlier metacodes session and names a shared place for
/// sessions, neither of which is MetaWork's to touch.
const CoreHome = struct {
    const earlier = ".metacodes/projects/0123456789abcdef/0123456789abcdef01234567/transcript.jsonl";

    fn init() !std.Io.Dir {
        std.Io.Dir.cwd().deleteTree(io, options.core_home) catch {};
        const home = try std.Io.Dir.cwd().createDirPathOpen(io, options.core_home, .{});
        errdefer home.close(io);
        try home.createDirPath(io, std.fs.path.dirnamePosix(earlier).?);
        try home.writeFile(io, .{ .sub_path = earlier, .data = "{}\n" });
        return home;
    }

    fn expectUntouched(home: std.Io.Dir) !void {
        for ([_][]const u8{ ".metask", "shared" }) |shared|
            try std.testing.expectError(error.FileNotFound, home.access(io, shared, .{}));
        const metacodes = try home.openDir(io, ".metacodes", .{ .iterate = true });
        defer metacodes.close(io);
        var walker = try metacodes.walk(allocator);
        defer walker.deinit();
        var entries: usize = 0;
        while (try walker.next(io)) |entry| {
            errdefer std.debug.print("found {s}\n", .{entry.path});
            try std.testing.expect(std.mem.startsWith(u8, entry.path, "projects"));
            entries += 1;
        }
        // The file and the directories that lead to it.
        try std.testing.expectEqual(4, entries);
        var buffer: [8]u8 = undefined;
        try std.testing.expectEqualStrings("{}\n", try home.readFile(io, earlier, &buffer));
    }
};

test "a deleted Task's long results go with it, now or at the next start, and another Task still reads its own" {
    const core_home = try CoreHome.init();
    defer core_home.close(io);
    var rig: Rig = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .home = undefined, .provider = undefined };
    defer rig.tmp.cleanup();
    for ([_][]const u8{ "home", "workspace", "automatic", "store", "agentcore" }) |name| try rig.tmp.dir.createDirPath(io, name);
    try rig.tmp.dir.writeFile(io, .{ .sub_path = "agentcore/models.toml", .data = "# empty\n" });
    rig.root = try rig.tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(rig.root);
    rig.home = try rig.tmp.dir.realPathFileAlloc(io, "home", allocator);
    defer allocator.free(rig.home);
    const state_directory = try std.fs.path.join(allocator, &.{ rig.root, "agentcore" });
    defer allocator.free(state_directory);
    rig.provider = try .start();
    defer rig.provider.deinit();
    try rig.host.open(&rig, state_directory);
    defer rig.host.close();
    try configureProvider(&rig.host.control, rig.provider.endpoint);

    const kept = try rig.create();
    const deleted = try rig.create();
    const deleted_last = try rig.create();
    try rig.say(kept, "long alpha");
    try rig.say(deleted, "long beta");
    try rig.say(deleted_last, "long gamma");
    const kept_path = try rig.resultsDirectory(kept);
    defer allocator.free(kept_path);
    const deleted_path = try rig.resultsDirectory(deleted);
    defer allocator.free(deleted_path);
    const last_path = try rig.resultsDirectory(deleted_last);
    defer allocator.free(last_path);
    for ([_][]const u8{ kept_path, deleted_path, last_path }) |path| {
        const results = try std.fs.path.join(allocator, &.{ path, "tool-results" });
        defer allocator.free(results);
        try std.Io.Dir.accessAbsolute(io, results, .{});
    }

    // The other Tasks' Sessions are open meanwhile.
    try rig.delete(deleted);
    try Rig.untilGone(deleted_path);
    try rig.say(kept, "read one");
    try std.testing.expect(try rig.provider.gotMiddleOf("alpha"));

    // The app quits between the commit and the files.
    rig.host.control.setCleanupPort(null);
    try rig.delete(deleted_last);
    try std.Io.Dir.accessAbsolute(io, last_path, .{});
    rig.host.close();
    try rig.host.open(&rig, state_directory);
    try Rig.untilGone(last_path);
    try rig.say(kept, "read two");
    try std.testing.expect(try rig.provider.gotMiddleOf("alpha"));
    try rig.tmp.dir.access(io, "agentcore/models.toml", .{});
    try CoreHome.expectUntouched(core_home);
}
