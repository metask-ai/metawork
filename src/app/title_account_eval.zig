//! Opt-in automatic-title evaluation (#600) on the existing development
//! login. Composed like the permission review's Account evaluation: the
//! data root's single-instance lease first, then the production Account
//! coordinator restores the session. Account remains the sole refresh
//! credential owner: no token is exported, nobody is signed in, and no
//! Product store, task tool, Bridge or Agent Session starts. The window is
//! created hidden (see build.zig) and stays hidden.
const std = @import("std");
const native = @import("native_sdk");
const runner = @import("runner");
const account = @import("metawork_account");
const identity = @import("metawork_app_identity");
const catalog_api = @import("product_models_metask");
const models_contract = @import("metawork_product_models_contract");
const evaluation = @import("title_evaluation");
const Coordinator = @import("account_coordinator").Coordinator;
const Platform = @import("account_platform_binding.zig").Adapter;
const Http = @import("metask_http_transport.zig").Adapter;
const CompletionHttp = @import("completion_http_transport.zig").Backend;
const Loopback = @import("metawork_oauth_loopback_transport").Adapter;
const Paths = @import("paths.zig").Paths;
const instance_lease = @import("instance_lease.zig");
const ports = @import("metawork_product_control_ports");

const poll_timer = 0x4d57_5449_544c_0001;

fn line(io: std.Io, value: anytype) !void {
    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &buffer);
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &output.interface);
    try output.interface.writeByte('\n');
    try output.interface.flush();
}

/// The route a Task's execution would hold for this candidate: its target
/// and credential. The generation only identifies a Task's binding.
fn executionInput(candidate: models_contract.SourceCandidateInput) models_contract.ConfigInput {
    return .{ .target = candidate.target, .api_key = candidate.api_key, .execution_generation = 1 };
}

const Lease = @import("metawork_account_contract").OwnedAuthorizationLease;

const Host = struct {
    init: std.process.Init,
    runtime: ?*native.Runtime = null,
    account_runtime: *account.Runtime,
    coordinator: *Coordinator,
    platform: ?Platform = null,
    http: *Http,
    /// Comma-separated model ids, `all` for every catalog model with a
    /// protocol, or `list` for the catalog alone.
    models: []const u8,
    revision: []const u8,
    /// `p1-a` (default): the product's request; `matrix` and `p1-b` add
    /// the comparisons.
    scope: evaluation.Scope,
    worker: ?std.Thread = null,
    lease: ?Lease = null,
    /// The worker asks the main thread, which alone may read Account, for
    /// a credential leased now; the main thread answers on `lease_ready`.
    lease_wanted: std.atomic.Value(bool) = .init(false),
    lease_ready: std.Io.Event = .unset,
    pending_lease: ?Lease = null,
    stop_requested: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    phase: enum { restoring, evaluating, billing, done } = .restoring,
    phase_start: std.Io.Clock.Timestamp,

    fn wake(context: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(context));
        if (self.runtime) |runtime| runtime.options.platform.services.wake() catch {};
    }

    fn commit(_: *anyopaque, value: ports.AccountCommit) void {
        value.assertValid();
    }

    fn settle(_: *anyopaque) void {}

    fn start(context: *anyopaque, runtime: *native.Runtime) !void {
        const self: *Host = @ptrCast(@alignCast(context));
        try line(self.init.io, .{ .kind = "title_evaluation_stage", .stage = "runtime_started" });
        self.runtime = runtime;
        runtime.hideWindow(1) catch {};
        self.platform = try Platform.init(runtime, self.init.io, std.Thread.getCurrentId());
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

    fn event(context: *anyopaque, runtime: *native.Runtime, value: native.Event) !void {
        const self: *Host = @ptrCast(@alignCast(context));
        switch (value) {
            .effects_wake => self.coordinator.drain(),
            .timer => |timer| {
                if (timer.id != poll_timer) {
                    _ = self.coordinator.tick();
                    return;
                }
                self.coordinator.drain();
            },
            else => return,
        }
        const elapsed = self.phase_start.durationTo(std.Io.Clock.Timestamp.now(self.init.io, .awake)).raw.toSeconds();
        switch (self.phase) {
            .restoring => {
                const view = self.account_runtime.view();
                if (view.state == .signed_out or elapsed > 60) {
                    // No sign-in is attempted: the evaluation stops here.
                    try line(self.init.io, .{ .kind = "account_unavailable", .state = view.state, .error_code = view.error_code });
                    self.failure = error.ExistingLoginUnavailable;
                    self.phase = .done;
                    try runtime.quitApp();
                } else if (view.state == .authenticated and view.summary.operation == .idle) {
                    try self.billing("before");
                    self.beginEvaluation() catch |failure| {
                        self.failure = failure;
                        self.phase = .done;
                        try runtime.quitApp();
                    };
                }
            },
            .evaluating => if (self.lease_wanted.load(.acquire)) {
                self.pending_lease = self.account_runtime.credential() catch null;
                self.lease_wanted.store(false, .release);
                self.lease_ready.set(self.init.io);
            } else if (self.finished.load(.acquire)) {
                self.worker.?.join();
                self.worker = null;
                self.phase = .billing;
                self.phase_start = std.Io.Clock.Timestamp.now(self.init.io, .awake);
                _ = self.coordinator.commandSink().submit(.refresh_summary);
            },
            .billing => if (self.account_runtime.view().summary.operation == .idle or elapsed > 45) {
                try self.billing("after");
                self.phase = .done;
                try runtime.quitApp();
            },
            .done => {},
        }
    }

    fn beginEvaluation(self: *Host) !void {
        self.lease = (try self.account_runtime.credential()) orelse return error.AuthorizationUnavailable;
        errdefer {
            self.lease.?.deinit();
            self.lease = null;
        }
        self.worker = try std.Thread.spawn(.{}, evaluate, .{self});
        self.phase = .evaluating;
    }

    fn evaluate(self: *Host) void {
        self.evaluateFallible() catch |failure| {
            self.failure = failure;
            line(self.init.io, .{ .kind = "title_evaluation_stopped", .reason = @errorName(failure) }) catch {};
        };
        self.finished.store(true, .release);
        wake(self);
    }

    fn emit(context: *anyopaque, value: *const evaluation.Sample) anyerror!void {
        const self: *Host = @ptrCast(@alignCast(context));
        try line(self.init.io, value.*);
    }

    fn note(context: *anyopaque, kind: []const u8, model: []const u8, reason: []const u8) anyerror!void {
        const self: *Host = @ptrCast(@alignCast(context));
        try line(self.init.io, .{ .kind = kind, .model = model, .reason = reason });
    }

    /// Worker thread. A credential leased by the main thread now; the
    /// previous lease is cleared. Stops the run when nobody is signed in.
    fn renewLease(self: *Host) ![]const u8 {
        self.lease_ready.reset();
        self.lease_wanted.store(true, .release);
        wake(self);
        self.lease_ready.waitTimeout(self.init.io, .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(30_000), .clock = .awake } }) catch return error.LeaseUnanswered;
        if (self.stop_requested.load(.acquire)) return error.Cancelled;
        const fresh = self.pending_lease orelse return error.ExistingLoginUnavailable;
        self.pending_lease = null;
        self.lease.?.deinit();
        self.lease = fresh;
        return self.lease.?.access_token;
    }

    /// The models under evaluation and their current routes. Each block
    /// re-prepares its model's candidate with a freshly leased credential.
    const Models = struct {
        host: *Host,
        catalog: *catalog_api.CatalogSession,
        names: [evaluation.max_models][]const u8 = undefined,
        candidates: [evaluation.max_models]models_contract.OwnedSourceCandidate = undefined,
        routes: [evaluation.max_models]evaluation.ModelRoute = undefined,
        count: usize = 0,

        fn add(self: *Models, view: models_contract.ModelView, bearer: []const u8) !void {
            if (self.count == evaluation.max_models) return error.TooManyModels;
            self.candidates[self.count] = try self.catalog.prepareSourceCandidate(view.id, 1, bearer);
            self.names[self.count] = view.id;
            self.routes[self.count] = .{ .config = executionInput(self.candidates[self.count].input()), .catalog_can_disable_reasoning = view.metadata.capabilities.can_disable_reasoning };
            self.count += 1;
        }

        fn deinit(self: *Models) void {
            for (self.candidates[0..self.count]) |*candidate| candidate.deinit();
        }

        fn fresh(context: *anyopaque, index: usize) anyerror!evaluation.ModelRoute {
            const self: *Models = @ptrCast(@alignCast(context));
            const bearer = try self.host.renewLease();
            const candidate = try self.catalog.prepareSourceCandidate(self.names[index], 1, bearer);
            self.candidates[index].deinit();
            self.candidates[index] = candidate;
            self.routes[index].config = executionInput(self.candidates[index].input());
            return self.routes[index];
        }
    };

    fn declaration(self: *Host, view: models_contract.ModelView, route: ?evaluation.ModelRoute) !void {
        const capabilities = view.metadata.capabilities;
        try line(self.init.io, .{
            .kind = "title_model",
            .model = view.id,
            .display_name = view.display_name,
            .protocol = if (route) |value| @tagName(value.config.target.protocol) else null,
            .catalog_can_disable_reasoning = capabilities.can_disable_reasoning,
            .route_can_disable_reasoning = if (route) |value| value.routeCanDisableReasoning() else null,
            .thinking_supported = capabilities.thinking.supported,
            .effort_supported = capabilities.effort.supported,
            .reasoning_effort_offered = view.reasoning_effort != null,
            .text_output = capabilities.output.text,
            .max_output_tokens = view.metadata.max_output_tokens,
        });
    }

    fn evaluateFallible(self: *Host) !void {
        // This worker exclusively owns the transferred lease and clears it on
        // every path. Neither the parent thread nor any projection reads it.
        defer self.lease.?.deinit();
        const lease = &self.lease.?;
        const gpa = self.init.gpa;
        var catalog = catalog_api.CatalogSession.init(gpa);
        defer catalog.deinit();
        try catalog.loadModels(self.http.modelsTransport(), lease.access_token, lease.principal_ref, null);
        var model_views: [models_contract.Limits.model_entries]models_contract.ModelView = undefined;
        const views = catalog.writeModelViews(&model_views);

        if (std.mem.eql(u8, self.models, "list")) {
            for (views) |view| {
                var candidate = catalog.prepareSourceCandidate(view.id, 1, lease.access_token) catch {
                    try self.declaration(view, null);
                    continue;
                };
                defer candidate.deinit();
                try self.declaration(view, .{ .config = executionInput(candidate.input()), .catalog_can_disable_reasoning = view.metadata.capabilities.can_disable_reasoning });
            }
            return;
        }

        var models: Models = .{ .host = self, .catalog = &catalog };
        defer models.deinit();
        if (std.mem.eql(u8, self.models, "all")) {
            for (views) |view| {
                models.add(view, lease.access_token) catch |err| switch (err) {
                    error.ModelNotFound => {
                        try self.declaration(view, null);
                        continue;
                    },
                    else => return err,
                };
                try self.declaration(view, models.routes[models.count - 1]);
            }
        } else {
            var names = std.mem.splitScalar(u8, self.models, ',');
            while (names.next()) |raw| {
                const name = std.mem.trim(u8, raw, " ");
                if (name.len == 0) continue;
                const view = for (views) |view| {
                    if (std.mem.eql(u8, view.id, name)) break view;
                } else {
                    try line(self.init.io, .{ .kind = "title_model_missing", .model = name });
                    return error.ModelNotInCatalog;
                };
                try models.add(view, lease.access_token);
                try self.declaration(view, models.routes[models.count - 1]);
            }
        }
        const count = models.count;
        if (count == 0) return error.InvalidEvaluationConfiguration;
        const planned = evaluation.plan(models.routes[0..count], self.revision, self.scope);
        try line(self.init.io, planned);
        if (planned.total_calls > evaluation.max_calls) return error.PlannedCallsOverLimit;

        var engine: @import("metawork_http_transport").Engine = undefined;
        engine.init(gpa, self.init.io);
        defer engine.deinit();
        var backend = CompletionHttp{ .http = &engine };
        var samples: evaluation.Run = .{
            .allocator = gpa,
            .io = self.init.io,
            .network = backend.transport(),
            .stop = &self.stop_requested,
            .emit_context = self,
            .emit_fn = emit,
            .note_fn = note,
            .scope = self.scope,
        };
        try evaluation.runMatrix(&samples, .{ .context = &models, .models = models.routes[0..count], .fresh_fn = Models.fresh });
        try line(self.init.io, .{ .kind = "title_evaluation_complete", .samples = samples.serial });
    }

    fn stop(context: *anyopaque, runtime: *native.Runtime) !void {
        const self: *Host = @ptrCast(@alignCast(context));
        self.stop_requested.store(true, .release);
        // A worker waiting for a lease must not wait out its timeout.
        self.lease_ready.set(self.init.io);
        if (self.worker) |worker| {
            worker.join(); // Each sample is bounded by the production 15 s deadline.
            self.worker = null;
            if (self.failure == null) self.failure = error.Cancelled;
        }
        self.coordinator.shutdown();
        self.coordinator.drain();
        runtime.cancelTimer(poll_timer) catch {};
        if (self.pending_lease) |*pending| pending.deinit();
        self.pending_lease = null;
        if (self.platform) |*platform| platform.deinit();
        self.runtime = null;
    }
};

pub fn run(init: std.process.Init) !void {
    if (identity.artifact_kind != .development) return error.DevelopmentArtifactRequired;
    const models = init.environ_map.get("METAWORK_TITLE_EVAL_MODELS") orelse return error.MissingEvaluationModels;
    const revision = init.environ_map.get("METAWORK_TITLE_EVAL_REVISION") orelse return error.MissingEvaluationRevision;
    if (models.len == 0 or revision.len == 0) return error.InvalidEvaluationConfiguration;
    const scope = evaluation.Scope.parse(init.environ_map.get("METAWORK_TITLE_EVAL_SCOPE")) orelse return error.InvalidEvaluationConfiguration;
    try line(init.io, .{ .kind = "title_evaluation_stage", .stage = "starting", .revision = revision, .scope = scope });
    var paths: Paths = undefined;
    try paths.init(init.io, init.gpa, init.environ_map, null);
    defer paths.deinit();
    // Same canonical root and lease as the desktop: never restore or rotate a
    // refresh token concurrently with another MetaWork Host.
    var lease = (try instance_lease.tryAcquire(init.io, paths.dataDir())) orelse {
        try line(init.io, .{ .kind = "title_evaluation_stage", .stage = "data_root_lease_held" });
        return error.DataRootLeaseHeld;
    };
    defer lease.deinit();
    try line(init.io, .{ .kind = "title_evaluation_stage", .stage = "primary_acquired" });
    var engine: @import("metawork_http_transport").Engine = undefined;
    engine.init(init.gpa, init.io);
    defer engine.deinit();
    var http = Http{ .http = &engine };
    var loopback = Loopback.init(init.io);
    defer loopback.deinit();
    var account_runtime: account.Runtime = undefined;
    var coordinator: Coordinator = undefined;
    var host = Host{ .init = init, .account_runtime = &account_runtime, .coordinator = &coordinator, .http = &http, .models = models, .revision = revision, .scope = scope, .phase_start = std.Io.Clock.Timestamp.now(init.io, .awake) };
    account_runtime = account.Runtime.init(init.gpa, init.io, std.Thread.getCurrentId(), http.accountTransport(), loopback.endpoint(), .{ .context = &host, .notify_fn = Host.wake });
    defer account_runtime.deinit();
    coordinator = Coordinator.init(&account_runtime, .{ .context = &host, .commit_fn = Host.commit, .settle_fn = Host.settle }, std.Thread.getCurrentId());
    try runner.runWithOptions(.{ .context = &host, .name = "MetaWork title evaluation", .start_fn = Host.start, .event_fn = Host.event, .stop_fn = Host.stop }, .{
        .app_name = "MetaWork title evaluation",
        .window_title = "MetaWork title evaluation",
        .bundle_id = identity.runnerBundleId(),
        .restore_state = false,
        .security = .{ .permissions = &.{} },
    }, init);
    if (host.failure) |failure| return failure;
    if (host.phase != .done) return error.EvaluationInterrupted;
}
