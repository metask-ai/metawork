//! A Task's Office request end to end: real Core, a local provider whose
//! model calls LoadPythonRuntime, Product Control, and Application's
//! component installer over a flat input directory (METAWORK_OFFICE_INPUT_DIR)
//! or, without one, a fetcher that never reaches a download site.
const f = @import("lifecycle_fixture");
const std = f.std;
const control_api = f.product_control;
const task_api = f.product_task;
const state = task_api.testing.state_module;
const component = @import("app_office_component");
const office_model = @import("metawork_product_office_component");
const options = @import("office_request_options");

const allocator = std.testing.allocator;
const io = std.testing.io;

const Provider = struct {
    child: std.process.Child,
    endpoint: []u8,

    fn start(trace: []const u8) !Provider {
        var child = try std.process.spawn(io, .{
            .argv = &.{ options.node_path, options.fixture_path, trace },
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

    fn deinit(self: *Provider) void {
        self.child.kill(io);
        allocator.free(self.endpoint);
    }
};

const Vault = struct {
    key: [64]u8 = @splat(0),
    len: usize = 0,
    fn generate(_: *anyopaque, slot: *[f.models_ports.credential_slot_bytes]u8) anyerror!void {
        @memcpy(slot, f.models_ports.credential_slot_prefix ++ ("1" ** 32));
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
    try std.testing.expect(control.createCustomProviderWithCredential("office-request-synthetic-key", .{
        .display_name = "Office request provider fixture",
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

const SchedulePersistence = struct {
    fn commit(_: ?*anyopaque, _: []const u8) control_api.SchedulePersistenceCommit {
        return .committed;
    }
    fn capability() control_api.SchedulePersistence {
        return .{ .enabled = true, .commit_fn = commit };
    }
    fn now(_: ?*anyopaque) ?u64 {
        return 2_000_000_000;
    }
    fn arm(_: ?*anyopaque, _: u64) bool {
        return true;
    }
    fn cancel(_: ?*anyopaque) void {}
    fn timer() control_api.ScheduleTimer {
        return .{ .enabled = true, .now_unix_seconds = now, .arm = arm, .cancel = cancel };
    }
};

/// Product's own completions: a Task's title, and the review of an
/// auto-review Task, which LoadPythonRuntime must never reach. A
/// review here denies, so reaching it would show in the tool's result.
const FixtureReviewer = struct {
    fn create(_: ?*anyopaque, a: std.mem.Allocator, binding: f.lifecycle.ModelBinding) anyerror!*f.lifecycle.Completion {
        return f.lifecycle.Completion.init(a, .{ .perform_fn = perform }, binding);
    }
    fn perform(_: ?*anyopaque, request: f.lifecycle.CompletionHttpRequest, _: *const f.lifecycle.CompletionCancellation, output: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
        const is_review = std.mem.indexOf(u8, request.body, "allow_once") != null;
        return f.completionAnswer(output, if (is_review) "{\"decision\":\"deny_once\",\"reason\":\"Office request fixture denies a reviewed operation.\"}" else "Office request fixture");
    }
};

/// The Run's other file readers, which these Runs never use.
const Unused = struct {
    fn perform(_: ?*anyopaque, _: f.lifecycle.CompletionHttpRequest, _: *const f.lifecycle.CompletionCancellation, _: []u8) f.lifecycle.CompletionTransportError!f.lifecycle.CompletionTransportResponse {
        return error.Unexpected;
    }
    fn open(_: std.Io, _: []const u8, _: []const u8) anyerror!std.Io.File {
        return error.AccessDenied;
    }
    fn read(_: std.Io, _: std.mem.Allocator, _: std.Io.File, _: f.lifecycle.read_office.Arguments, _: [32]u8, _: *const std.atomic.Value(bool)) f.lifecycle.read_office.Outcome {
        return .{ .failed = .unavailable };
    }
};

/// A component generation already on disk, the way an installation leaves
/// one, and the installer narrowed to it: a Download then verifies it in
/// full and makes it current without fetching anything (the installer's
/// reuse path). It lets the whole flow run without a download site.
const SmallGeneration = struct {
    const name = "generation-0123456789abcdef0123456789abcdef";
    const module = "python/Lib/mod.py";
    const source = "VALUE = 1\n";
    const inventory = std.fmt.comptimePrint("{{\"{s}\":\"{s}\"}}", .{ module, digestHex(source) });
    const index = digestHex(inventory);

    fn digestHex(comptime bytes: []const u8) [64]u8 {
        @setEvalBranchQuota(100_000);
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &sum, .{});
        return std.fmt.bytesToHex(sum, .lower);
    }

    fn narrow(coordinator: *component.Coordinator) void {
        coordinator.installer.spec.indexSha256 = &index;
        coordinator.installer.spec.installedBytes = source.len;
        coordinator.installer.spec.executable = module;
    }

    fn publish(rig: *Rig) !void {
        const root = "data/components/office-python/";
        try rig.tmp.dir.createDirPath(io, root ++ name ++ "/python/Lib");
        try rig.tmp.dir.writeFile(io, .{ .sub_path = root ++ name ++ "/" ++ module, .data = source });
        try rig.tmp.dir.writeFile(io, .{ .sub_path = root ++ name ++ "/inventory.json", .data = inventory });
        try rig.tmp.dir.writeFile(io, .{ .sub_path = root ++ name ++ "/sizes.json", .data = std.fmt.comptimePrint("{{\"{s}\":{d}}}", .{ module, source.len }) });
        try rig.tmp.dir.writeFile(io, .{ .sub_path = root ++ name ++ "/owner.sha256", .data = rig.coordinator.installer.spec.sha256 });
        try rig.tmp.dir.writeFile(io, .{ .sub_path = root ++ "current", .data = name });
    }
};

const Rig = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    workspace: [:0]u8,
    trace: []u8,
    provider: Provider,
    runtime: *f.lifecycle.Runtime,
    vault: Vault = .{},
    history: task_api.history.FileStore,
    configuration: f.config_file.testing.Directory,
    typed_history: f.TypedHistory,
    checkpoints: task_api.checkpoint_store.FileStore,
    automatic_root: control_api.AutomaticWorkspaceRoot,
    control: control_api.Runtime,
    wakes: f.ControlWakes = .{},
    fetcher: component.TestFetcher,
    coordinator: component.Coordinator,
    snapshot: []u8,

    fn init(self: *Rig, input_dir: ?[]const u8) !void {
        self.wakes = .{};
        self.fetcher = .{ .input_dir = input_dir };
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        for ([_][]const u8{ "home", "workspace", "automatic", "store", "data" }) |name| try self.tmp.dir.createDirPath(io, name);
        self.root = try self.tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(self.root);
        self.workspace = try self.tmp.dir.realPathFileAlloc(io, "workspace", allocator);
        errdefer allocator.free(self.workspace);
        self.trace = try std.fs.path.join(allocator, &.{ self.root, "trace.jsonl" });
        errdefer allocator.free(self.trace);
        self.snapshot = try allocator.alloc(u8, 512 * 1024);
        errdefer allocator.free(self.snapshot);
        self.provider = try Provider.start(self.trace);
        errdefer self.provider.deinit();
        self.runtime = try f.lifecycle.Runtime.init(io, allocator, .{
            .max_sessions = 2,
            .event_ready_notifier = .{ .context = &self.wakes, .notify_fn = f.ControlWakes.eventReady },
        });
        errdefer {
            self.runtime.shutdown() catch unreachable;
            self.runtime.deinit();
        }
        const store = try std.fs.path.join(allocator, &.{ self.root, "store" });
        defer allocator.free(store);
        self.history = try task_api.history.FileStore.init(io, store);
        errdefer self.history.deinit();
        self.typed_history = .{ .file_store = &self.history };
        errdefer self.typed_history.deinit();
        self.checkpoints = try task_api.checkpoint_store.FileStore.init(io, store);
        errdefer self.checkpoints.deinit();
        const automatic = try std.fs.path.join(allocator, &.{ self.root, "automatic" });
        defer allocator.free(automatic);
        self.automatic_root = try control_api.AutomaticWorkspaceRoot.open(io, allocator, automatic);
        errdefer self.automatic_root.deinit();
        const home = try std.fs.path.join(allocator, &.{ self.root, "home" });
        defer allocator.free(home);
        var configuration = f.productControlConfiguration();
        configuration.change_notifier = .{ .context = &self.wakes, .wake = f.ControlWakes.changed };
        configuration.directories.canonical_user_home = home;
        configuration.directories.testing_automatic_workspace_root = &self.automatic_root;
        configuration.completion_factory = .{ .create_fn = FixtureReviewer.create };
        configuration.task_persistence = self.typed_history.capability();
        configuration.checkpoint_store = .{ .file_store = &self.checkpoints };
        configuration.schedule_persistence = SchedulePersistence.capability();
        configuration.schedule_timer = SchedulePersistence.timer();
        configuration.file_readers = .{
            .transport = .{ .perform_fn = Unused.perform },
            .decoder = .{ .decode_fn = control_api.TestSupport.attachment_images.decode },
            .office_reader = Unused.read,
            .open_file = Unused.open,
        };
        self.control = try control_api.Runtime.init(allocator, io, self.runtime.runtimePort(), .{
            // Two Runs wait at once.
            .worker_count = 2,
            .queue_capacity = 2,
            .max_tasks = 2,
            .max_scheduled_tasks = 1,
            .max_runs_per_task = 4,
        }, configuration);
        errdefer self.control.deinit();
        self.configuration = .at(store);
        try self.control.startCustomProviders(f.models_ports.testing.files(self.configuration.path()), self.vault.capability());
        errdefer self.control.stopCustomProviders();
        try configureProvider(&self.control, self.provider.endpoint);
        // Application's half of the component, as the app wires it: the
        // installer wakes Control, and each pass collects its reports.
        const components = try std.fs.path.join(allocator, &.{ self.root, "data", "components" });
        defer allocator.free(components);
        self.coordinator = try component.Coordinator.init(allocator, io, components, @embedFile("office_input_lock"), self.fetcher.fetcher(), .{ .context = &self.wakes, .wake_fn = wakeControl }, self.control.officeComponentManagement(), null);
        if (input_dir == null) SmallGeneration.narrow(&self.coordinator);
        self.control.attachOfficeComponentJobs(self.coordinator.jobs());
        self.coordinator.start();
        try self.waitComponent(.not_installed);
    }

    fn deinit(self: *Rig) void {
        self.control.stopCustomProviders();
        // As the app quits: no request is kept, and the installer goes first.
        self.control.beginShutdown();
        self.control.attachOfficeComponentJobs(null);
        self.coordinator.deinit();
        self.control.shutdownExecutor();
        self.control.deinit();
        self.automatic_root.deinit();
        self.checkpoints.deinit();
        self.typed_history.deinit();
        self.history.deinit();
        self.runtime.shutdown() catch unreachable;
        self.runtime.deinit();
        std.crypto.secureZero(u8, &self.vault.key);
        self.provider.deinit();
        allocator.free(self.snapshot);
        allocator.free(self.trace);
        allocator.free(self.workspace);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn wakeControl(context: ?*anyopaque) anyerror!void {
        _ = f.ControlWakes.changed(context);
    }

    /// One effects wake, in the app's order: the installer's reports, then
    /// the Agent's events and Control's pass.
    fn turn(self: *Rig) !void {
        self.coordinator.drain();
        try self.control.drainAgentEvents();
        self.control.syncLifecycle();
    }

    fn view(self: *Rig, task_id: u64) ![]const u8 {
        return self.control.writeViewFixture(self.snapshot, .{ .task_id = task_id });
    }

    fn task(self: *Rig, task_id: u64) *state.Task {
        return self.control.testTask(task_id).?;
    }

    /// Waits for the component's phase. Progress renews the wait's deadline,
    /// which bounds a lost wake, not an installation.
    fn waitComponent(self: *Rig, phase: office_model.Phase) !void {
        var wait = self.wakes.begin();
        var last = self.control.office_python.snapshot();
        while (true) : (try wait.next()) {
            try self.turn();
            const now = self.control.office_python.snapshot();
            if (now.phase == phase) return;
            if (now.phase != last.phase or now.received != last.received)
                wait.deadline = .fromNow(io, f.WakeWait.limit);
            last = now;
        }
    }

    /// Waits until the Run waits with this request, whose card offers to do
    /// without the component or not. The Run is under way.
    fn waitCard(self: *Rig, task_id: u64, run_id: u64, request_id: u64, can_decline: bool) !void {
        var buffer: [96]u8 = undefined;
        const card = try std.fmt.bufPrint(&buffer, "\"officeRequest\":{{\"runId\":\"{d}\",\"requestId\":\"{d}\",\"canDecline\":{}}}", .{ run_id, request_id, can_decline });
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            if (std.mem.indexOf(u8, try self.view(task_id), card) != null) break;
        }
        // Everywhere the Task shows, it waits on the user exactly while the
        // card has something for them to decide.
        const shown = try self.view(task_id);
        for ([_][]const u8{ "\"signal\":\"attention\"", "\"activity\":{\"kind\":\"waiting_user\"}" }) |sign|
            try std.testing.expectEqual(can_decline, std.mem.indexOf(u8, shown, sign) != null);
        try std.testing.expect(self.task(task_id).runtime.active_operation == .run);
    }

    /// Waits until the Run has ended and its Task is idle, and until the
    /// projection shows `expected` in the Task page. A permission request
    /// fails the test: LoadPythonRuntime asks on its own card.
    fn waitRun(self: *Rig, task_id: u64, run_id: u64, expected: []const u8) !task_api.RunOutcome {
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            const record = self.task(task_id);
            if (record.runtime.pending_ui_request_id != 0) return error.UnexpectedPermissionRequest;
            const run = state.findRun(record.durable.runs, run_id) orelse continue;
            const terminal = state.productTerminalFacts(run) orelse continue;
            if (record.runtime.active_operation != .none or record.runtime.worker_leases.hasLive()) continue;
            if (std.mem.indexOf(u8, try self.view(task_id), expected) == null) continue;
            return terminal.outcome;
        }
    }

    fn traced(self: *Rig, comptime kind: []const u8, index: usize) ![]u8 {
        const trace = try std.Io.Dir.cwd().readFileAlloc(io, self.trace, allocator, .limited(1024 * 1024));
        defer allocator.free(trace);
        var lines = std.mem.splitScalar(u8, trace, '\n');
        var seen: usize = 0;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "{\"kind\":\"" ++ kind ++ "\"")) continue;
            if (seen == index) return allocator.dupe(u8, line);
            seen += 1;
        }
        return error.MissingTrace;
    }

    /// Waits for a Run newer than `after` to have its record, and returns it.
    fn waitRunAfter(self: *Rig, task_id: u64, after: u64) !u64 {
        var wait = self.wakes.begin();
        while (true) : (try wait.next()) {
            try self.turn();
            var newest: u64 = 0;
            for (self.task(task_id).durable.runs) |entry| if (entry) |run| {
                newest = @max(newest, run.id);
            };
            if (newest > after) return newest;
        }
    }

    fn runs(self: *Rig, task_id: u64) usize {
        var count: usize = 0;
        for (self.task(task_id).durable.runs) |entry| count += @intFromBool(entry != null);
        return count;
    }
};

/// A Task in `mode` whose Run found the component not installed and waits.
fn asks(rig: *Rig, mode: control_api.ApprovalMode, text: []const u8) !struct { task: u64, run: u64 } {
    const task_id = try rig.control.createTask(.{ .workspace_root = rig.workspace, .trust = .explicitly_trusted, .approval_mode = mode }, try control_api.TestSupport.fixtureModelSelection(&rig.control));
    try std.testing.expectEqual(.accepted, (try rig.control.sendInput("ask", task_id, .{ .text = text })).outcome);
    const run_id = try rig.waitRunAfter(task_id, 0);
    try rig.waitCard(task_id, run_id, 1, true);
    return .{ .task = task_id, .run = run_id };
}

/// On the card of the first request of `run_id`.
fn answer(rig: *Rig, task_id: u64, run_id: u64, action: control_api.Runtime.OfficeAction) !bool {
    return rig.control.answerOfficeRequest(task_id, run_id, 1, rig.control.office_python.snapshot().revision, action);
}

/// The Run that waited went on to its end by itself, with `status`.
fn expectTold(rig: *Rig, task_id: u64, run_id: u64, index: usize, status: []const u8) !void {
    try std.testing.expectEqual(task_api.RunOutcome.completed, try rig.waitRun(task_id, run_id, "\"officeRequest\":null"));
    try std.testing.expectEqual(@as(usize, 1), rig.runs(task_id));
    const line = try rig.traced("dependencies", index);
    defer allocator.free(line);
    const parsed = try std.json.parseFromSlice(struct { kind: []const u8, @"error": bool, content: []const u8 }, allocator, line, .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.@"error");
    const told = try std.json.parseFromSlice(struct { status: []const u8, python: ?[]const u8 = null, version: ?[]const u8 = null }, allocator, parsed.value.content, .{});
    defer told.deinit();
    try std.testing.expectEqualStrings(status, told.value.status);
    if (!std.mem.eql(u8, status, "ready")) return std.testing.expect(told.value.python == null);
    // The interpreter the Run was given exists.
    try std.testing.expect(std.fs.path.isAbsolute(told.value.python.?));
    try std.Io.Dir.cwd().access(io, told.value.python.?, .{});
    try std.testing.expectEqualStrings(rig.control.office_python.snapshot().version, told.value.version.?);
}

test "Runs wait for the Office component, through a download that failed, and go on by themselves once it is there" {
    var rig: Rig = undefined;
    try rig.init(null);
    defer rig.deinit();
    // Two Tasks want it, one of them in the default mode: automatic review.
    const first = try asks(&rig, .auto_review, "Write the quarterly report as a Word document.");
    const second = try asks(&rig, .manual, "Write the budget as an Excel workbook.");
    // Nothing is fetched before the user says so, and no answer was given.
    try std.testing.expectEqual(@as(usize, 0), rig.fetcher.mirror_calls + rig.fetcher.upstream_calls);
    try std.testing.expectError(error.MissingTrace, rig.traced("dependencies", 0));
    // The download fails: both go on waiting, and either card offers again.
    try std.testing.expect(try answer(&rig, first.task, first.run, .install));
    try rig.waitComponent(.failed);
    try rig.waitCard(first.task, first.run, 1, true);
    try rig.waitCard(second.task, second.run, 1, true);
    try std.testing.expectError(error.MissingTrace, rig.traced("dependencies", 0));
    // The component's files are on disk by now: this Download verifies them
    // in full instead of fetching.
    try SmallGeneration.publish(&rig);
    try std.testing.expect(try answer(&rig, second.task, second.run, .install));
    try rig.waitComponent(.ready);
    try expectTold(&rig, first.task, first.run, 0, "ready");
    try expectTold(&rig, second.task, second.run, 1, "ready");
    // The request is over: its card answers nothing any more.
    try std.testing.expect(!try answer(&rig, first.task, first.run, .install));
}

test "a Run that waits goes on with the component installed from its inputs" {
    const input_dir = std.process.Environ.getAlloc(std.testing.environ, allocator, "METAWORK_OFFICE_INPUT_DIR") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return error.SkipZigTest,
        else => return err,
    };
    defer allocator.free(input_dir);
    var rig: Rig = undefined;
    try rig.init(input_dir);
    defer rig.deinit();
    const asked = try asks(&rig, .auto_review, "Write the quarterly report as a Word document.");
    try std.testing.expect(try answer(&rig, asked.task, asked.run, .install));
    // While it downloads the card offers no second installation, nor to do
    // without it.
    try rig.waitCard(asked.task, asked.run, 1, false);
    try std.testing.expect(!try answer(&rig, asked.task, asked.run, .install));
    try std.testing.expect(!try answer(&rig, asked.task, asked.run, .decline));
    try rig.waitComponent(.ready);
    try std.testing.expect(rig.fetcher.mirror_calls != 0);
    try expectTold(&rig, asked.task, asked.run, 0, "ready");
}

test "a Run told no goes on without the component, and an unattended one never waits" {
    var rig: Rig = undefined;
    try rig.init(null);
    defer rig.deinit();
    // A scheduled occurrence's Run: nobody to answer, so no card.
    const scheduled = try rig.control.createScheduledTask(.{
        .title = "Scheduled Office report",
        .model_selection = try control_api.TestSupport.fixtureModelSelection(&rig.control),
        .approval_mode = .manual,
        .input = "Write the weekly report as a Word document.",
        .recurrence = .{ .once = .{ .at_unix_seconds = 4_000_000_000 } },
    });
    const unattended = try rig.control.runScheduledTaskNow(scheduled, 1);
    try expectTold(&rig, unattended, try rig.waitRunAfter(unattended, 0), 0, "unattended");

    const asked = try asks(&rig, .manual, "Write the report as a Word document.");
    try std.testing.expect(try answer(&rig, asked.task, asked.run, .decline));
    try expectTold(&rig, asked.task, asked.run, 1, "declined");
    try std.testing.expect(!try answer(&rig, asked.task, asked.run, .install));
    try std.testing.expectEqual(office_model.Phase.not_installed, rig.control.office_python.snapshot().phase);
    try std.testing.expectEqual(@as(usize, 0), rig.fetcher.mirror_calls + rig.fetcher.upstream_calls);
}

test "an inserted message ends the wait and its card, a queued one does not, and the Run may ask anew" {
    var rig: Rig = undefined;
    try rig.init(null);
    defer rig.deinit();
    const asked = try asks(&rig, .manual, "Write the report as a Word document.");
    try std.testing.expectEqual(.accepted, (try rig.control.sendInput("csv", asked.task, .{ .text = "A CSV file will do." })).outcome);
    for (0..3) |_| try rig.turn();
    try rig.waitCard(asked.task, asked.run, 1, true);
    try std.testing.expectError(error.MissingTrace, rig.traced("dependencies", 0));
    try std.testing.expect(rig.control.insertTaskInput(asked.task, "csv") == .accepted);
    // The fixture's model reads the message and calls again.
    try rig.waitCard(asked.task, asked.run, 2, true);
    const read = try rig.traced("turn", 1);
    defer allocator.free(read);
    for ([_][]const u8{ "A CSV file will do.", "user_message" }) |seen| try std.testing.expect(std.mem.indexOf(u8, read, seen) != null);
    // A late click on the first card decides nothing for the second.
    try std.testing.expect(!try answer(&rig, asked.task, asked.run, .decline));
    try std.testing.expect(!try answer(&rig, asked.task, asked.run, .install));
    try rig.waitCard(asked.task, asked.run, 2, true);
    try std.testing.expect(try rig.control.answerOfficeRequest(asked.task, asked.run, 2, rig.control.office_python.snapshot().revision, .decline));
    try expectTold(&rig, asked.task, asked.run, 0, "declined");
}

test "a Stop and a deletion end the wait at once, and a goal does not go on meanwhile" {
    var rig: Rig = undefined;
    try rig.init(null);
    defer rig.deinit();
    const stopped = try asks(&rig, .manual, "/goal Write the report as a Word document.");
    for (0..3) |_| try rig.turn();
    try std.testing.expectEqual(@as(usize, 1), rig.runs(stopped.task));
    try std.testing.expectEqual(.active, rig.task(stopped.task).goal.?.state);
    try rig.control.cancel(stopped.task, stopped.run);
    // The card goes with the Stop, not with the Run's end.
    try std.testing.expect(std.mem.indexOf(u8, try rig.view(stopped.task), "\"officeRequest\":null") != null);
    try std.testing.expectEqual(task_api.RunOutcome.cancelled, try rig.waitRun(stopped.task, stopped.run, "\"officeRequest\":null"));
    const deleted = try asks(&rig, .manual, "Write the budget as an Excel workbook.");
    try rig.control.deleteTask(deleted.task);
    var wait = rig.wakes.begin();
    while (true) : (try wait.next()) {
        try rig.turn();
        if (rig.control.testTask(deleted.task) == null) break;
    }
    try std.testing.expectError(error.MissingTrace, rig.traced("dependencies", 0));
}
