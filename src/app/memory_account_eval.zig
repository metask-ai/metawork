//! Opt-in memory evaluation on the existing development login. Composed like
//! the title evaluation: the data root's single-instance lease first, then
//! the production Account coordinator restores the session; no token is
//! exported, nobody is signed in, and the window is created hidden (see
//! build.zig) and stays hidden.
//!
//! Unlike the title evaluation this one runs real Tasks: the production
//! Product Control, Models following Account for the Metask catalog, and the
//! execution process (this executable again) with canonical Core. Everything
//! Product keeps is in a folder made for this run in the system's temporary
//! directory -- memory, the two project folders, the automatic workspaces,
//! Core's state -- and removed at the end; the development application's
//! own data is read for the login alone. Task history is not persisted.
//!
//! The evaluation itself (tests/memory_eval.zig) runs on a worker thread and
//! asks this main thread, which alone touches Product Control, for each step
//! (memory_eval_control.zig): it refuses every approval a Run asks for, and
//! stops a Run past its Tool calls or its deadline.
const std = @import("std");
const native = @import("native_sdk");
const runner = @import("runner");
const agent = @import("metawork_agent");
const account = @import("metawork_account");
const identity = @import("metawork_app_identity");
const models_contract = @import("metawork_product_models_contract");
const product_control = @import("metawork_product_control");
const evaluation = @import("memory_evaluation");
const control_side = @import("memory_evaluation_control");
const execution_client = @import("app_execution_client");
const fs_engine = @import("metawork_fs_engine");
const Coordinator = @import("account_coordinator").Coordinator;
const ModelsCoordinator = @import("models_coordinator").Coordinator;
const Platform = @import("account_platform_binding.zig").Adapter;
const Http = @import("metask_http_transport.zig").Adapter;
const Loopback = @import("metawork_oauth_loopback_transport").Adapter;
const ModelsVault = @import("models_automation_vault.zig").Vault;
const fs_clients = @import("fs_clients.zig");
const Paths = @import("paths.zig").Paths;
const instance_lease = @import("instance_lease.zig");
const sensitive_places = @import("sensitive_places.zig");
const data_directories = @import("data_directories.zig");
const ConfigFiles = @import("config_files.zig").ConfigFiles;
const account_contract = @import("metawork_account_contract");

const poll_timer = 0x4d57_4d45_4d4f_0001;

/// What the link to the execution process must agree on, from app.zig.
pub const Link = struct {
    identity: @FieldType(execution_client.Options, "identity"),
    message_limits: @FieldType(execution_client.Options, "message_limits"),
    queue_limits: @FieldType(execution_client.Options, "queue_limits"),
};

fn line(io: std.Io, value: anytype) !void {
    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &buffer);
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &output.interface);
    try output.interface.writeByte('\n');
    try output.interface.flush();
}

/// The folders this run made: memory and Core's state in `data`, the
/// projects next to it.
const RunRoot = struct {
    parent: []const u8,
    name: [48]u8,
    root: [:0]u8,
    home: []u8,
    data: []u8,
    automatic: []u8,
    attachments: []u8,
    project_p: []u8,
    project_q: []u8,

    fn create(io: std.Io, gpa: std.mem.Allocator, parent: []const u8) !RunRoot {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        var self: RunRoot = undefined;
        self.parent = parent;
        self.name = @splat(0);
        _ = std.fmt.bufPrint(&self.name, "metawork-memory-eval-{x}", .{std.mem.readInt(u64, &seed, .little)}) catch unreachable;
        const name = std.mem.sliceTo(&self.name, 0);
        const temp = try std.Io.Dir.openDirAbsolute(io, parent, .{});
        defer temp.close(io);
        for ([_][]const u8{ "home", "data", "automatic", "attachments", evaluation.Place.project_p.folder().?, evaluation.Place.project_q.folder().? }) |sub| {
            const path = try std.fs.path.join(gpa, &.{ name, sub });
            defer gpa.free(path);
            try temp.createDirPath(io, path);
        }
        self.root = try temp.realPathFileAlloc(io, name, gpa);
        self.home = try std.fs.path.join(gpa, &.{ self.root, "home" });
        self.data = try std.fs.path.join(gpa, &.{ self.root, "data" });
        self.automatic = try std.fs.path.join(gpa, &.{ self.root, "automatic" });
        self.attachments = try std.fs.path.join(gpa, &.{ self.root, "attachments" });
        self.project_p = try std.fs.path.join(gpa, &.{ self.root, evaluation.Place.project_p.folder().? });
        self.project_q = try std.fs.path.join(gpa, &.{ self.root, evaluation.Place.project_q.folder().? });
        // The project files are written at the start of each scenario
        // (memory_eval_control.zig, Side.restoreProjects).
        return self;
    }

    fn removeAndFree(self: *RunRoot, io: std.Io, gpa: std.mem.Allocator) bool {
        const removed = removed: {
            const temp = std.Io.Dir.openDirAbsolute(io, self.parent, .{}) catch break :removed false;
            defer temp.close(io);
            temp.deleteTree(io, std.mem.sliceTo(&self.name, 0)) catch break :removed false;
            break :removed true;
        };
        for ([_][]u8{ self.home, self.data, self.automatic, self.attachments, self.project_p, self.project_q }) |path| gpa.free(path);
        gpa.free(self.root);
        return removed;
    }
};

const Host = struct {
    init: std.process.Init,
    runtime: ?*native.Runtime = null,
    account_runtime: *account.Runtime,
    coordinator: *Coordinator,
    models: *ModelsCoordinator,
    models_vault: *ModelsVault,
    models_started: bool = false,
    control: *product_control.Runtime,
    control_ready: bool = false,
    /// Where the automatic workspaces' root is configured, as the desktop
    /// keeps it: without it, a Task with no project has nowhere to run.
    automatic_store: *product_control.AutomaticWorkspaceRootConfigurationFileStore,
    configs: *const ConfigFiles,
    execution: *execution_client.Owner,
    files: product_control.memory.store.Files,
    platform: ?Platform = null,
    run_root: *const RunRoot,
    sensitive: []const sensitive_places.Place,
    requested_models: []const u8,
    revision: []const u8,
    scenarios: []const *const evaluation.Scenario,
    scenario_names: []const []const u8,
    steps: evaluation.Steps,
    model_ids: [evaluation.max_models][]const u8 = undefined,
    model_count: usize = 0,
    secret_storage: [48]u8 = undefined,
    secret: []const u8 = "",
    view: []u8,
    side: ?control_side.Side = null,

    worker: ?std.Thread = null,
    finished: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    phase: enum { restoring, catalog, evaluating, billing, done } = .restoring,
    phase_start_ms: i64,

    fn wake(context: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(context));
        if (self.runtime) |runtime| runtime.options.platform.services.wake() catch {};
    }

    fn controlChanged(context: ?*anyopaque) bool {
        wake(context.?);
        return true;
    }

    fn agentEventsReady(context: ?*anyopaque) agent.EventReadyNotification {
        wake(context.?);
        return .scheduled;
    }

    fn followAuthorization(context: *anyopaque, authorization: account_contract.Authorization) void {
        const models: *ModelsCoordinator = @ptrCast(@alignCast(context));
        models.follow(authorization);
    }

    fn report(context: ?*anyopaque, kind: []const u8, reason: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(context.?));
        line(self.init.io, .{ .kind = kind, .reason = reason }) catch {};
    }

    fn quit(self: *Host, failure: ?anyerror) void {
        if (failure) |value| if (self.failure == null) {
            self.failure = value;
        };
        self.phase = .done;
        if (self.runtime) |runtime| runtime.quitApp() catch {};
    }

    fn start(context: *anyopaque, runtime: *native.Runtime) !void {
        const self: *Host = @ptrCast(@alignCast(context));
        try line(self.init.io, .{ .kind = "memory_evaluation_stage", .stage = "runtime_started" });
        self.runtime = runtime;
        runtime.hideWindow(1) catch {};
        self.platform = try Platform.init(runtime, self.init.io, std.Thread.getCurrentId());
        const control = self.control;
        control.* = try product_control.Runtime.init(self.init.gpa, self.init.io, self.execution.runtimePort(), .{ .worker_count = 4, .queue_capacity = 8, .max_tasks = 50 }, .{
            .change_notifier = .{ .context = self, .wake = controlChanged },
            .directories = .{
                .canonical_user_home = self.run_root.home,
                .product_data_root = self.run_root.data,
                .automatic_workspace_system_root = self.run_root.automatic,
                .automatic_workspace_configuration_store = self.automatic_store,
                .attachments_root = self.run_root.attachments,
                .sensitive_places = self.sensitive,
            },
        });
        self.control_ready = true;
        // As App.start installs them: Control reads Account and Models
        // through these ports only.
        control.setAccountProjectionCredentials(self.account_runtime.accessTokenProjection());
        control.setMetaskCredentials(self.models.metaskCredentials());
        control.setAccountAuthorization(self.coordinator.authorizationQuery());
        control.setAccountUnauthorizedReport(self.coordinator.unauthorizedReport());
        self.coordinator.setCredentialRenewal(control.metaskCredentialRenewal());
        self.models.setUnauthorizedReport(self.coordinator.unauthorizedReport());
        // The catalog request wakes this loop when it ends; without a way to
        // wake, Models refuses to start it.
        self.models.setProbeNotifier(.{ .context = self, .notify_fn = wake });
        self.models.start(.{ .custom_models = self.configs.file(.custom_models), .reasoning_efforts = self.configs.file(.reasoning_efforts) }, self.models_vault.port());
        self.models_started = true;
        {
            const directory = try data_directories.path(self.init.gpa, self.run_root.data, .memory);
            defer self.init.gpa.free(directory);
            control.openMemory(self.files, data_directories.open(self.init.io, self.files, directory, .{}), self.configs.file(.memory));
        }
        try runtime.startTimer(poll_timer, 250 * std.time.ns_per_ms, true);
        self.coordinator.start(self.platform.?.ports());
    }

    fn billing(self: *Host, stage: []const u8) !void {
        const history = self.account_runtime.view().summary.history;
        try line(self.init.io, .{
            .kind = "account_billing",
            .stage = stage,
            .availability = history.availability,
            .error_code = history.error_code,
            .latest_day = if (history.days.len > 0) history.days[history.days.len - 1] else null,
            // A run that crosses midnight needs the day before as well.
            .recent_days = history.days[history.days.len -| 3..],
            .attribution = "whole-account recorded cost; concurrent usage and delayed billing may affect the delta",
        });
    }

    fn event(context: *anyopaque, runtime: *native.Runtime, incoming: native.Event) !void {
        const self: *Host = @ptrCast(@alignCast(context));
        _ = runtime;
        switch (incoming) {
            .effects_wake => {},
            .timer => |timer| if (timer.id != poll_timer) {
                _ = self.coordinator.tick();
                return;
            },
            else => return,
        }
        if (!self.control_ready) return;
        self.coordinator.drain();
        _ = self.coordinator.tick();
        self.models.drain();
        self.control.drainAgentEvents() catch |failure| report(self, "memory_evaluation_drain_failed", @errorName(failure));
        self.control.syncLifecycle();
        const elapsed_s = @divFloor(control_side.nowMs(self.init.io) - self.phase_start_ms, 1000);
        switch (self.phase) {
            .restoring => {
                const view = self.account_runtime.view();
                const state: evaluation.AccountState = switch (view.state) {
                    .signed_out => .signed_out,
                    .authenticated => .authenticated,
                    else => .other,
                };
                switch (evaluation.restoreStep(state, view.summary.operation == .idle, elapsed_s)) {
                    .wait => {},
                    .unavailable => {
                        // No sign-in is attempted: the evaluation stops here.
                        try line(self.init.io, .{ .kind = "account_unavailable", .state = view.state, .error_code = view.error_code });
                        self.quit(error.ExistingLoginUnavailable);
                    },
                    .ready => {
                        try self.billing("before");
                        self.phase = .catalog;
                        self.phase_start_ms = control_side.nowMs(self.init.io);
                    },
                }
            },
            .catalog => {
                const provider = self.metaskProvider();
                const state: evaluation.CatalogState = if (provider) |found| switch (found.catalog_state) {
                    .ready => .ready,
                    .needs_authentication, .loading => .loading,
                    .failed, .unavailable => .unavailable,
                } else .loading;
                switch (evaluation.catalogStep(state, elapsed_s)) {
                    .wait => {},
                    .unavailable => {
                        try line(self.init.io, .{
                            .kind = "memory_catalog_unavailable",
                            .state = if (provider) |found| @tagName(found.catalog_state) else "absent",
                            .error_code = if (provider) |found| @tagName(found.error_code) else null,
                            .diagnostic = if (provider) |found| found.safe_diagnostic else null,
                        });
                        self.quit(error.CatalogUnavailable);
                    },
                    .ready => self.beginEvaluation(provider.?) catch |failure| {
                        line(self.init.io, .{ .kind = "memory_evaluation_stopped", .reason = @errorName(failure) }) catch {};
                        self.quit(failure);
                    },
                }
            },
            .evaluating => if (self.finished.load(.acquire)) {
                self.worker.?.join();
                self.worker = null;
                self.phase = .billing;
                self.phase_start_ms = control_side.nowMs(self.init.io);
                _ = self.coordinator.commandSink().submit(.refresh_summary);
            } else self.side.?.serve(),
            .billing => if (self.account_runtime.view().summary.operation == .idle or elapsed_s > 45) {
                try self.billing("after");
                self.quit(null);
            },
            .done => {},
        }
    }

    fn metaskProvider(self: *Host) ?models_contract.ProviderView {
        for (self.control.modelsView().providers) |provider| {
            if (std.mem.eql(u8, provider.id, models_contract.metask_source_id)) return provider;
        }
        return null;
    }

    /// A new Task's model: the catalog's current generations, read when the
    /// Task is created.
    fn select(context: *anyopaque, model: usize) anyerror!product_control.NewTaskModelSelectionInput {
        const self: *Host = @ptrCast(@alignCast(context));
        const provider = self.metaskProvider() orelse return error.CatalogUnavailable;
        if (provider.catalog_state != .ready) return error.CatalogUnavailable;
        return .{
            .target = .{ .source_id = models_contract.metask_source_id, .model_id = self.model_ids[model] },
            .expected_source_generation = provider.source_generation,
            .expected_catalog_generation = provider.catalog_generation,
        };
    }

    fn beginEvaluation(self: *Host, provider: models_contract.ProviderView) !void {
        if (std.mem.eql(u8, self.requested_models, "list")) {
            for (provider.models) |model| try line(self.init.io, .{ .kind = "memory_model", .model = model.id, .display_name = model.display_name });
            self.quit(null);
            return;
        }
        var names = std.mem.splitScalar(u8, self.requested_models, ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " ");
            if (name.len == 0) continue;
            const found = for (provider.models) |model| {
                if (std.mem.eql(u8, model.id, name)) break model;
            } else {
                try line(self.init.io, .{ .kind = "memory_model_missing", .model = name });
                return error.ModelNotInCatalog;
            };
            if (self.model_count == evaluation.max_models) return error.TooManyModels;
            for (self.model_ids[0..self.model_count]) |taken| if (std.mem.eql(u8, taken, name)) return error.InvalidEvaluationConfiguration;
            self.model_ids[self.model_count] = name;
            self.model_count += 1;
            try line(self.init.io, .{ .kind = "memory_model", .model = found.id, .display_name = found.display_name });
        }
        if (self.model_count == 0) return error.InvalidEvaluationConfiguration;
        const planned = evaluation.plan(self.model_count, self.scenarios, self.scenario_names, self.revision, self.steps);
        try line(self.init.io, planned);
        if (planned.request_ceiling > evaluation.max_planned_requests) return error.PlannedCallsOverLimit;

        self.side = .{
            .allocator = self.init.gpa,
            .io = self.init.io,
            .control = self.control,
            .view = self.view,
            .workspace_p = try self.control.openWorkspace(.{ .workspace_root = self.run_root.project_p, .trust = .explicitly_trusted }),
            .workspace_q = try self.control.openWorkspace(.{ .workspace_root = self.run_root.project_q, .trust = .explicitly_trusted }),
            .project_p_root = self.run_root.project_p,
            .project_q_root = self.run_root.project_q,
            .selection = .{ .context = self, .select_fn = select },
            .wake = .{ .context = self, .wake_fn = wake },
            .report = .{ .context = self, .report_fn = report },
        };
        var seed: [8]u8 = undefined;
        self.init.io.random(&seed);
        var prng = std.Random.DefaultPrng.init(std.mem.readInt(u64, &seed, .little));
        self.secret = evaluation.syntheticKey(prng.random(), &self.secret_storage);
        self.worker = try std.Thread.spawn(.{}, evaluate, .{self});
        self.phase = .evaluating;
    }

    /// Worker thread: the whole evaluation, step by step through the side.
    fn evaluate(self: *Host) void {
        self.evaluateFallible() catch |failure| {
            self.failure = failure;
            line(self.init.io, .{ .kind = "memory_evaluation_stopped", .reason = @errorName(failure) }) catch {};
        };
        self.finished.store(true, .release);
        wake(self);
    }

    fn evaluateFallible(self: *Host) !void {
        const side = &self.side.?;
        var buffer: [16 * 1024]u8 = undefined;
        var output = std.Io.File.stdout().writerStreaming(self.init.io, &buffer);
        var evaluation_run: evaluation.Run = .{
            .allocator = self.init.gpa,
            .driver = side.driver(),
            .models = self.model_ids[0..self.model_count],
            .scenarios = self.scenarios,
            .secret = self.secret,
            .stop = &side.cancelled,
            .out = &output.interface,
            .steps = self.steps,
        };
        try evaluation_run.runAll();
        try line(self.init.io, .{ .kind = "memory_evaluation_complete", .samples = evaluation_run.serial });
    }

    fn stop(context: *anyopaque, runtime: *native.Runtime) !void {
        const self: *Host = @ptrCast(@alignCast(context));
        // A worker waiting for an answer must not wait out its timeout.
        if (self.side) |*side| side.cancel();
        if (self.worker) |worker| {
            worker.join();
            self.worker = null;
            if (self.failure == null) self.failure = error.Cancelled;
        }
        if (self.control_ready) {
            self.control.shutdownExecutor();
            self.control.syncLifecycle();
        }
        if (self.models_started) {
            self.models.shutdown();
            self.models.drain();
        }
        self.coordinator.shutdown();
        self.coordinator.drain();
        runtime.cancelTimer(poll_timer) catch {};
        if (self.platform) |*platform| platform.deinit();
        self.runtime = null;
    }
};

pub fn run(init: std.process.Init, link: Link) !void {
    if (identity.artifact_kind != .development) return error.DevelopmentArtifactRequired;
    const models = init.environ_map.get("METAWORK_MEMORY_EVAL_MODELS") orelse return error.MissingEvaluationModels;
    const revision = init.environ_map.get("METAWORK_MEMORY_EVAL_REVISION") orelse return error.MissingEvaluationRevision;
    if (models.len == 0 or revision.len == 0) return error.InvalidEvaluationConfiguration;
    var selected_storage: [evaluation.scenarios.len]*const evaluation.Scenario = undefined;
    const selected = try evaluation.select(init.environ_map.get("METAWORK_MEMORY_EVAL_SCENARIOS"), &selected_storage);
    var names_storage: [evaluation.scenarios.len][]const u8 = undefined;
    for (selected, 0..) |scenario, index| names_storage[index] = scenario.id;
    const names = names_storage[0..selected.len];
    const steps = evaluation.Steps.parse(init.environ_map.get("METAWORK_MEMORY_EVAL_STEPS")) orelse return error.InvalidEvaluationConfiguration;
    try line(init.io, .{ .kind = "memory_evaluation_stage", .stage = "starting", .revision = revision, .scenarios = names, .steps = steps });

    var paths: Paths = undefined;
    try paths.init(init.io, init.gpa, init.environ_map, null);
    defer paths.deinit();
    // Same canonical root and lease as the desktop: never restore or rotate a
    // refresh token concurrently with another MetaWork Host.
    var lease = (try instance_lease.tryAcquire(init.io, paths.dataDir())) orelse {
        try line(init.io, .{ .kind = "memory_evaluation_stage", .stage = "data_root_lease_held" });
        return error.DataRootLeaseHeld;
    };
    defer lease.deinit();
    try line(init.io, .{ .kind = "memory_evaluation_stage", .stage = "primary_acquired" });

    const temp_parent = init.environ_map.get("TEMP") orelse init.environ_map.get("TMPDIR") orelse init.environ_map.get("TMP") orelse "/tmp";
    var run_root = try RunRoot.create(init.io, init.gpa, temp_parent);
    defer {
        const removed = run_root.removeAndFree(init.io, init.gpa);
        line(init.io, .{ .kind = "memory_evaluation_stage", .stage = "run_folder_removed", .removed = removed }) catch {};
    }
    try line(init.io, .{ .kind = "memory_evaluation_stage", .stage = "run_folder_created" });

    // Reading these is a person's call, as in the desktop: what it resolves
    // for this user (the home folder, %APPDATA%, %LOCALAPPDATA% and the
    // development data root), and the run's own data folder, where its
    // memory is. A model's Read there asks, and the evaluation refuses.
    var user_places = try sensitive_places.resolve(init.gpa, .{
        .home = paths.canonical_user_home,
        .data = paths.dataDir(),
        .roaming_app_data = init.environ_map.get("APPDATA"),
        .local_app_data = init.environ_map.get("LOCALAPPDATA"),
    });
    defer user_places.deinit(init.gpa);
    var run_places = try sensitive_places.resolve(init.gpa, .{ .home = null, .data = run_root.data });
    defer run_places.deinit(init.gpa);
    const sensitive = try std.mem.concat(init.gpa, sensitive_places.Place, &.{ user_places.places, run_places.places });
    defer init.gpa.free(sensitive);

    const view = try init.gpa.alloc(u8, control_side.view_bytes);
    defer init.gpa.free(view);
    var files: fs_engine.Engine = undefined;
    files.init(init.io);
    defer if (files.close(.fromNow(init.io, .{ .clock = .awake, .raw = .fromMilliseconds(2000) }))) files.deinit();
    var engine: @import("metawork_http_transport").Engine = undefined;
    engine.init(init.gpa, init.io);
    defer engine.deinit();
    var http = Http{ .http = &engine };
    var loopback = Loopback.init(init.io);
    defer loopback.deinit();

    var account_runtime: account.Runtime = undefined;
    var coordinator: Coordinator = undefined;
    var models_coordinator: ModelsCoordinator = undefined;
    var models_vault: ModelsVault = .{};
    defer models_vault.deinit();
    // Released after Product Control, which reads it until it is gone.
    var directories = try data_directories.paths(init.gpa, run_root.data);
    defer data_directories.freePaths(init.gpa, &directories);
    const configs: ConfigFiles = .init(init.io, files.files(@intFromEnum(fs_clients.Client.config_files)), null, &directories);
    var automatic_store: product_control.AutomaticWorkspaceRootConfigurationFileStore = .{ .file = try configs.file(.automatic_workspaces) };
    var control: product_control.Runtime = undefined;
    const execution = try init.gpa.create(execution_client.Owner);
    defer init.gpa.destroy(execution);
    var host = Host{
        .init = init,
        .account_runtime = &account_runtime,
        .coordinator = &coordinator,
        .models = &models_coordinator,
        .models_vault = &models_vault,
        .control = &control,
        .automatic_store = &automatic_store,
        .configs = &configs,
        .execution = execution,
        .files = files.files(@intFromEnum(fs_clients.Client.memory)),
        .run_root = &run_root,
        .sensitive = sensitive,
        .requested_models = models,
        .revision = revision,
        .scenarios = selected,
        .scenario_names = names,
        .steps = steps,
        .view = view,
        .phase_start_ms = control_side.nowMs(init.io),
    };
    const state_directory = try data_directories.path(init.gpa, run_root.data, .agentcore);
    defer init.gpa.free(state_directory);
    // The execution process is this executable again, with the run's data
    // folder: Core's state and its fault record go there.
    try execution.init(init.io, init.gpa, .{
        .spawn = .{ .self = .{ .directory = state_directory } },
        .identity = link.identity,
        .message_limits = link.message_limits,
        .queue_limits = link.queue_limits,
        .wake = .{ .context = &host, .notify_fn = Host.agentEventsReady },
        .data_root = run_root.data,
    });
    // After Product has let go of every Session: deferred calls run in reverse.
    defer execution.deinit();
    account_runtime = account.Runtime.init(init.gpa, init.io, std.Thread.getCurrentId(), http.accountTransport(), loopback.endpoint(), .{ .context = &host, .notify_fn = Host.wake });
    defer account_runtime.deinit();
    // Account is released after Product Control: Control reads it until
    // it is gone.
    defer if (host.control_ready) {
        control.clearAccountProjectionCredentials();
        control.deinit();
    };
    coordinator = Coordinator.init(&account_runtime, control.accountCommitSink(), std.Thread.getCurrentId());
    models_coordinator = ModelsCoordinator.init(coordinator.credentialSource(), http.modelsTransport(), control.modelsManagement(), std.Thread.getCurrentId(), init.io);
    coordinator.setFollower(.{ .context = &models_coordinator, .follow_fn = Host.followAuthorization });
    try runner.runWithOptions(.{ .context = &host, .name = "MetaWork memory evaluation", .start_fn = Host.start, .event_fn = Host.event, .stop_fn = Host.stop }, .{
        .app_name = "MetaWork memory evaluation",
        .window_title = "MetaWork memory evaluation",
        .bundle_id = identity.runnerBundleId(),
        .restore_state = false,
        .security = .{ .permissions = &.{} },
    }, init);
    if (host.failure) |failure| return failure;
    if (host.phase != .done) return error.EvaluationInterrupted;
}
