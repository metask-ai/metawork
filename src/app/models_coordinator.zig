const std = @import("std");
const agent = @import("metawork_agent");
const account_contract = @import("metawork_account_contract");
const models_contract = @import("metawork_product_models_contract");
const models_ports = @import("product_models_ports");
const models_metask = @import("product_models_metask");
const metask_transport = @import("metask_transport");
const control_ports = @import("metawork_product_control_ports");
const agent_protocol = @import("product_agent_protocol_adapter");
const product_task = @import("metawork_product_task");
const product_workspace = @import("metawork_product_workspace");
const image_output = @import("image_output");
const media_job_output = @import("media_job_output");

/// What a generated file is named by.
pub const Clock = media_job_output.Clock;

pub const ProbeNotifier = struct {
    context: *anyopaque,
    notify_fn: *const fn (*anyopaque) void,

    fn notify(self: ProbeNotifier) void {
        self.notify_fn(self.context);
    }
};

/// The Agent's probe outcome as Product names it. The tags match name for
/// name; a new one on either side fails to compile here.
fn testResult(outcome: agent.ProviderProbeOutcome) models_contract.CustomModelTestResult {
    const Failure = models_contract.CustomModelTestFailure;
    return switch (outcome) {
        .connected => .connected,
        .failed => |failed| .{ .failed = .{
            .reason = switch (failed.reason) {
                inline else => |tag| @field(Failure.Reason, @tagName(tag)),
            },
            .http_status = failed.http_status,
            .category = if (failed.category) |category| switch (category) {
                inline else => |tag| @field(Failure.Category, @tagName(tag)),
            } else null,
            .transport = if (failed.transport) |transport| switch (transport) {
                inline else => |tag| @field(Failure.Transport, @tagName(tag)),
            } else null,
        } },
    };
}

const ProbeJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    completion_transport: agent.CompletionTransport,
    notifier: ProbeNotifier,
    source_id: []u8,
    model_id: []u8,
    expected_provider_revision: u64,
    expected_source_generation: u64,
    expected_catalog_generation: u64,
    execution: ?models_contract.OwnedConfig = null,
    cancellation: agent.ProviderProbeCancellation = .{},
    /// What the probe came to; a probe that never finished did not connect.
    result: models_contract.CustomModelTestResult = .{ .failed = .{ .reason = .run_failed } },
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        completion_transport: agent.CompletionTransport,
        notifier: ProbeNotifier,
        command_value: models_contract.CustomModelTestCommand,
    ) std.mem.Allocator.Error!*ProbeJob {
        const self = try allocator.create(ProbeJob);
        errdefer allocator.destroy(self);
        const source_id = try allocator.dupe(
            u8,
            command_value.model.source_id,
        );
        errdefer allocator.free(source_id);
        const model_id = try allocator.dupe(u8, command_value.model.model_id);
        errdefer allocator.free(model_id);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .completion_transport = completion_transport,
            .notifier = notifier,
            .source_id = source_id,
            .model_id = model_id,
            .expected_provider_revision = command_value.expected_provider_revision,
            .expected_source_generation = command_value.expected_source_generation,
            .expected_catalog_generation = command_value.expected_catalog_generation,
        };
        return self;
    }

    fn installExecution(
        self: *ProbeJob,
        execution: *models_contract.OwnedConfig,
    ) void {
        std.debug.assert(self.execution == null);
        self.execution = execution.take();
    }

    fn start(self: *ProbeJob) std.Thread.SpawnError!void {
        std.debug.assert(self.execution != null);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *ProbeJob) void {
        const execution = &self.execution.?;
        const input = execution.input();
        self.result = testResult(agent.runProviderProbe(self.io, self.completion_transport, .{
            .target = .{
                .provider_id = input.target.provider_id,
                .protocol = agent_protocol.toAgent(input.target.protocol),
                .base_url = input.target.base_url,
                .model = input.target.model,
            },
            .credential = input.api_key,
        }, &self.cancellation));
        execution.deinit();
        self.execution = null;
        self.finished.store(true, .release);
        self.notifier.notify();
    }

    fn join(self: *ProbeJob) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn cancel(self: *ProbeJob) void {
        self.cancellation.request();
    }

    fn command(self: *const ProbeJob) models_contract.CustomModelTestCommand {
        return .{
            .model = .{
                .source_id = self.source_id,
                .model_id = self.model_id,
            },
            .expected_provider_revision = self.expected_provider_revision,
            .expected_source_generation = self.expected_source_generation,
            .expected_catalog_generation = self.expected_catalog_generation,
        };
    }

    fn deinit(self: *ProbeJob) void {
        std.debug.assert(self.thread == null);
        if (self.execution) |*execution| execution.deinit();
        self.allocator.free(self.model_id);
        self.allocator.free(self.source_id);
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }
};

/// One request of Models to the gateway on a thread of its own. It holds the
/// one credential it was given until it ends, and tells Account of a 401.
fn MetaskJob(comptime Request: type) type {
    return struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        transport: metask_transport.Transport,
        notifier: ProbeNotifier,
        /// Models' own number for a catalog request; a menu read has none.
        request_id: u64 = 0,
        authorization_generation: u64,
        lease: account_contract.OwnedAuthorizationLease,
        lease_active: bool = true,
        /// Whose request it is, for the main thread: the worker lets go of the
        /// lease as soon as it ends.
        account: []const u8,
        cancellation: metask_transport.Cancellation,
        completion: ?Request.Completion = null,
        failure: models_contract.CatalogFailure = .{ .code = .catalog_invalid, .retryable = false },
        unauthorized: ?account_contract.UnauthorizedReport = null,
        finished: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        const Job = @This();

        fn create(
            allocator: std.mem.Allocator,
            io: std.Io,
            transport: metask_transport.Transport,
            notifier: ProbeNotifier,
            lease: *account_contract.OwnedAuthorizationLease,
        ) std.mem.Allocator.Error!*Job {
            const self = try allocator.create(Job);
            errdefer allocator.destroy(self);
            const account = try allocator.dupe(u8, lease.principal_ref);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .transport = transport,
                .notifier = notifier,
                .authorization_generation = lease.authorization_generation,
                .lease = lease.take(),
                .account = account,
                .cancellation = metask_transport.Cancellation.init(io),
            };
            return self;
        }

        fn start(self: *Job) std.Thread.SpawnError!void {
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }

        fn run(self: *Job) void {
            defer {
                self.lease.deinit();
                self.lease_active = false;
                self.finished.store(true, .release);
                self.notifier.notify();
            }
            const control: metask_transport.RequestControl = .{
                .cancellation = &self.cancellation,
                .deadline = .fromNow(self.io, .{ .raw = Request.timeout, .clock = .boot }),
            };
            var http: models_contract.CatalogHttp = .{};
            self.completion = Request.perform(self.allocator, self.transport, &self.lease, control, &http) catch |err| {
                // What it means for the next try is Models' to say.
                self.failure = models_metask.failure(err);
                self.failure.http = http;
                // The gateway's reason is not parsed: Account asks Metask itself.
                if (err == error.Unauthorized) if (self.unauthorized) |report| report.report(self.authorization_generation, .other, Request.consumer);
                return;
            };
        }

        fn cancel(self: *Job) void {
            self.cancellation.cancel();
        }

        fn join(self: *Job) void {
            const thread = self.thread orelse return;
            thread.join();
            self.thread = null;
        }

        fn deinit(self: *Job) void {
            std.debug.assert(self.thread == null);
            if (self.completion) |*completion| completion.deinit();
            if (self.lease_active) self.lease.deinit();
            const allocator = self.allocator;
            allocator.free(self.account);
            self.* = undefined;
            allocator.destroy(self);
        }
    };
}

const CatalogJob = MetaskJob(struct {
    const Completion = models_metask.OwnedCatalogCompletion;
    const consumer: account_contract.CredentialConsumer = .catalog;
    const timeout: std.Io.Duration = .fromSeconds(30);

    fn perform(allocator: std.mem.Allocator, transport: metask_transport.Transport, lease: *const account_contract.OwnedAuthorizationLease, control: metask_transport.RequestControl, http: *models_contract.CatalogHttp) models_metask.Error!Completion {
        var session = models_metask.CatalogSession.init(allocator);
        defer session.deinit();
        defer http.* = session.http;
        try session.loadModels(transport, lease.access_token, lease.principal_ref, control);
        return .init(&session);
    }
});

/// One fact of the model menu: the one request for it, and the read waiting
/// for an answer. Each fact goes by itself, so neither waits for the other.
fn MenuRead(comptime fact: models_contract.MenuFact) type {
    return struct {
        job: ?*Job = null,
        read: ?models_contract.MenuSink(fact) = null,

        const Self = @This();
        const Job = MetaskJob(struct {
            const Completion = models_metask.MenuAnswer(fact);
            const consumer: account_contract.CredentialConsumer = switch (fact) {
                .load => .model_load,
                .ratio => .model_ratios,
            };
            /// Within the time the Renderer waits for its answer.
            const timeout: std.Io.Duration = .fromSeconds(8);

            fn perform(allocator: std.mem.Allocator, transport: metask_transport.Transport, lease: *const account_contract.OwnedAuthorizationLease, control: metask_transport.RequestControl, http: *models_contract.CatalogHttp) models_metask.Error!Completion {
                return .load(allocator, transport, lease.access_token, lease.principal_ref, control, http);
            }
        });

        fn begin(self: *Self, owner: *Coordinator, read: models_contract.MenuSink(fact)) void {
            self.read = read;
            // One cancelled for another account has its place until it ends;
            // the drain then sends one for this read.
            if (self.job == null) self.request(owner);
        }

        fn request(self: *Self, owner: *Coordinator) void {
            const exhausted: models_contract.CatalogFailure = .{ .code = .local_resource_exhausted, .cause = error.OutOfMemory, .retryable = false };
            // Nobody signed in, or a login still being confirmed: Account says so.
            var lease = (owner.credentials.take() catch return self.fail(owner, exhausted)) orelse return self.answer(null);
            defer lease.deinit();
            const notifier = owner.probe_notifier orelse return self.answer(null);
            const job = Job.create(std.heap.c_allocator, owner.io, owner.metask_transport, notifier, &lease) catch return self.fail(owner, exhausted);
            job.unauthorized = owner.unauthorized;
            job.start() catch {
                job.deinit();
                return self.fail(owner, exhausted);
            };
            self.job = job;
        }

        fn fail(self: *Self, owner: *Coordinator, failure: models_contract.CatalogFailure) void {
            owner.management.recordMenuReadFailure(fact, failure);
            self.answer(null);
        }

        fn answer(self: *Self, models: ?[]const fact.Model()) void {
            const read = self.read orelse return;
            self.read = null;
            read.answer(models);
        }

        /// What was asked for one account is never answered for another.
        fn follow(self: *Self, authorization: account_contract.Authorization) void {
            const job = self.job orelse return;
            // A read waiting behind a cancelled request came after it.
            if (job.cancellation.isCancelled()) return;
            switch (authorization) {
                .checking, .recovering => return,
                .signed_out => {},
                .available => |current| if (std.mem.eql(u8, job.account, current.account_id)) return,
            }
            job.cancel();
            self.answer(null);
        }

        fn drain(self: *Self, owner: *Coordinator) void {
            const job = self.job orelse return;
            if (!job.finished.load(.acquire)) return;
            job.join();
            defer job.deinit();
            self.job = null;
            if (job.cancellation.isCancelled()) {
                if (self.read != null) self.request(owner);
            } else if (job.completion) |*completion| {
                self.answer(completion.models);
            } else self.fail(owner, job.failure);
        }

        /// The Bridge has already settled whoever was waiting.
        fn shutdown(self: *Self) void {
            self.read = null;
            const job = self.job orelse return;
            job.cancel();
            job.join();
            job.deinit();
            self.job = null;
        }
    };
}

/// The one platform timer the catalog uses.
pub const timer_id: u64 = 0x4d57_4d44;

/// Application binder for Models effects. Product Control owns consumer scope
/// and registry/default-selection policy; Account is one borrowed credential
/// per operation and the authorization each of its commits leaves. When to
/// ask for the Metask catalog, whether to retry and what anyone sees are
/// Models' own: this binder runs the timer and the request it is told to.
pub const Coordinator = struct {
    pub const Host = struct {
        context: ?*anyopaque,
        now_ns_fn: *const fn (?*anyopaque) u64,
        start_timer_fn: *const fn (?*anyopaque, u64, u64, bool) anyerror!void,
        cancel_timer_fn: *const fn (?*anyopaque, u64) anyerror!void,
    };

    io: std.Io,
    credentials: account_contract.CredentialSource,
    metask_transport: metask_transport.Transport,
    management: control_ports.ModelsManagement,
    main_thread_id: std.Thread.Id,
    probe_notifier: ?ProbeNotifier = null,
    completion_transport: ?agent.CompletionTransport = null,
    probe_job: ?*ProbeJob = null,
    catalog_job: ?*CatalogJob = null,
    load: MenuRead(.load) = .{},
    ratios: MenuRead(.ratio) = .{},
    host: ?Host = null,
    /// Where a 401 on the Account token goes.
    unauthorized: ?account_contract.UnauthorizedReport = null,
    /// What generated files are named by; UTC until it is set.
    clock: Clock = .{},

    pub fn init(
        credentials: account_contract.CredentialSource,
        transport: metask_transport.Transport,
        management: control_ports.ModelsManagement,
        main_thread_id: std.Thread.Id,
        io: std.Io,
    ) Coordinator {
        return .{
            .io = io,
            .credentials = credentials,
            .metask_transport = transport,
            .management = management,
            .main_thread_id = main_thread_id,
        };
    }

    pub fn setProbeNotifier(self: *Coordinator, notifier: ?ProbeNotifier) void {
        self.probe_notifier = notifier;
    }

    pub fn setUnauthorizedReport(self: *Coordinator, report: account_contract.UnauthorizedReport) void {
        self.unauthorized = report;
    }

    pub fn setClock(self: *Coordinator, clock: Clock) void {
        self.clock = clock;
    }

    pub fn setHost(self: *Coordinator, host: Host) void {
        self.host = host;
    }

    /// MetaWork came to the front or left it; the beat runs only in front.
    pub fn setActive(self: *Coordinator, active: bool) void {
        self.assertMainThread();
        self.management.setMetaskCatalogActive(active);
        self.reconcile();
    }

    pub fn setCompletionTransport(
        self: *Coordinator,
        transport: agent.CompletionTransport,
    ) void {
        self.completion_transport = transport;
    }

    pub fn commandSink(self: *Coordinator) models_contract.CommandSink {
        return .{ .context = self, .submit_fn = submitCommand };
    }

    /// Models' Metask credential port over Account's one way out for the
    /// current credential: each read takes one lease, copies it into the
    /// reader's storage and zeroes it at once.
    pub fn metaskCredentials(self: *Coordinator) models_ports.MetaskCredentials {
        return .{ .context = self, .read_fn = readMetaskCredential };
    }

    fn readMetaskCredential(context: *anyopaque, account_storage: []u8, token_storage: []u8) std.mem.Allocator.Error!?models_ports.MetaskCredential {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        self.assertMainThread();
        var lease = (try self.credentials.take()) orelse return null;
        defer lease.deinit();
        if (lease.principal_ref.len > account_storage.len or lease.access_token.len > token_storage.len) return null;
        @memcpy(account_storage[0..lease.principal_ref.len], lease.principal_ref);
        @memcpy(token_storage[0..lease.access_token.len], lease.access_token);
        return .{
            .account = account_storage[0..lease.principal_ref.len],
            .token = token_storage[0..lease.access_token.len],
            .generation = lease.authorization_generation,
        };
    }

    pub fn imageRunPreparation(self: *Coordinator) control_ports.ImageRunPreparation {
        return .{ .context = self, .prepare_fn = prepareImageRun };
    }

    pub fn videoRunPreparation(self: *Coordinator) control_ports.MediaJobPreparation {
        return .{ .context = self, .prepare_fn = prepareVideoRun };
    }

    pub fn audioRunPreparation(self: *Coordinator) control_ports.MediaJobPreparation {
        return .{ .context = self, .prepare_fn = prepareAudioRun };
    }

    const PreparedMedia = struct {
        candidate: models_contract.OwnedMediaCandidate,
        generation: u64,
    };

    fn prepareMedia(self: *Coordinator, kind: models_contract.MediaKind) ?PreparedMedia {
        self.assertMainThread();
        // Models takes the credential of this moment through its port, as
        // it does for dialogue; the candidate carries its generation.
        const candidate = switch (self.management.prepareMediaCandidate(kind)) {
            .ready => |value| value,
            .rejected => return null,
        };
        return .{ .candidate = candidate, .generation = candidate.credential_generation };
    }

    /// A media execution's output and the transport it sends through, which
    /// tells Account of a 401 on the token it sends now: a renewal of the
    /// Run replaces it, and its generation with it.
    fn MediaOwner(comptime Output: type) type {
        return struct {
            output: Output,
            inner: agent.CompletionTransport,
            unauthorized: ?account_contract.UnauthorizedReport,
            generation: ?product_task.MediaCredentialGeneration = null,
            /// A Run's jobs, noted as they come and go. Null for an execution
            /// that submits none.
            jobs: ?JobNotes = null,
            /// The credential of an execution no Run renews.
            credentials: product_task.MediaCredentials = .{},

            const Owner = @This();

            /// Takes the output over, also when it answers null.
            fn create(coordinator: *Coordinator, output: Output, inner: agent.CompletionTransport) ?*Owner {
                const owner = std.heap.c_allocator.create(Owner) catch {
                    var unowned = output;
                    unowned.deinit();
                    return null;
                };
                owner.* = .{ .output = output, .inner = inner, .unauthorized = coordinator.unauthorized };
                return owner;
            }

            fn follow(self: *Owner, credentials: *const product_task.MediaCredentials) void {
                self.generation = credentials.watchGeneration();
            }

            fn transport(self: *Owner) agent.CompletionTransport {
                return .{
                    .context = self,
                    .perform_fn = perform,
                    .signal_cancellation_fn = if (self.inner.signal_cancellation_fn != null) signal else null,
                };
            }

            fn perform(context: ?*anyopaque, request: agent.CompletionHttpRequest, cancellation: *const agent.CompletionCancellation, buffer: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
                const self: *Owner = @ptrCast(@alignCast(context.?));
                const submits = request.method == .post and self.jobs != null;
                // A job whose number could not be kept is never submitted.
                if (submits) self.jobs.?.reserve() catch {
                    if (request.evidence) |evidence| evidence.* = .{ .send = .not_sent };
                    return error.ResourceLimit;
                };
                var submitted: ?agent.MediaJobId = null;
                defer if (submits) self.jobs.?.noteSubmitted(submitted);
                const response = try self.inner.perform(request, cancellation, buffer);
                if (submits) {
                    // Read without the heap: a number the gateway gave is kept.
                    var memory = std.heap.stackFallback(8 * 1024, std.heap.c_allocator);
                    submitted = agent.submittedMediaJob(self.jobs.?.kind, memory.get(), response);
                }
                if (response.status == 401 and carriesCredential(request)) if (self.unauthorized) |report| if (self.generation) |generation|
                    report.report(generation.current(), .other, .media);
                return response;
            }

            /// A file is downloaded from the address the gateway named without
            /// the token: whoever serves it says nothing of the account.
            fn carriesCredential(request: agent.CompletionHttpRequest) bool {
                for (request.headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "Authorization")) return true;
                return false;
            }

            fn signal(context: ?*anyopaque, cancellation: *agent.CompletionCancellation) void {
                const self: *Owner = @ptrCast(@alignCast(context.?));
                self.inner.signal_cancellation_fn.?(self.inner.context, cancellation);
            }

            fn release(context: *anyopaque) void {
                const self: *Owner = @ptrCast(@alignCast(context));
                if (self.generation) |*generation| generation.deinit();
                if (self.jobs) |*jobs| jobs.deinit();
                self.credentials.deinit();
                self.output.deinit();
                std.heap.c_allocator.destroy(self);
            }

            fn jobOutput(self: *Owner) agent.MediaJobOutput {
                return .{ .context = self, .commit_fn = commitJob, .leave_fn = leaveJob };
            }

            fn leaveJob(context: *anyopaque, id: *const agent.MediaJobId, left: agent.MediaJobLeft) void {
                const self: *Owner = @ptrCast(@alignCast(context));
                if (self.jobs) |*jobs| jobs.note(.{ .left = .{ .id = id.*, .unanswered = left == .unanswered } });
            }

            /// Notes whatever decides about the job's file for good: where it
            /// was saved, or that there will be none.
            fn commitJob(context: *anyopaque, id: *const agent.MediaJobId, file: ?*std.Io.Reader, length: ?u64, cancellation: *const agent.CompletionCancellation) agent.MediaJobOutcome {
                const self: *Owner = @ptrCast(@alignCast(context));
                const output = self.output.port();
                const outcome = output.commit_fn(output.context, id, file, length, cancellation);
                if (self.jobs) |*jobs| switch (outcome) {
                    .saved => |saved| jobs.note(.{ .saved = .{ .id = id.*, .file = saved } }),
                    .failed => |failure| if (file == null or switch (failure) {
                        .cancelled, .download_failed, .unavailable => false,
                        else => true,
                    }) jobs.note(.{ .ended = id.* }),
                };
                return outcome;
            }

            fn takeJobNote(context: *anyopaque) ?product_task.MediaJobNote {
                const self: *Owner = @ptrCast(@alignCast(context));
                return if (self.jobs) |*jobs| jobs.take() else null;
            }
        };
    }

    /// What a Run's worker saw of its jobs, for the main thread to take. The
    /// worker never waits for it.
    const JobNotes = struct {
        io: std.Io,
        kind: agent.MediaJobKind,
        notifier: ?ProbeNotifier,
        mutex: std.Io.Mutex = .init,
        notes: std.ArrayList(product_task.MediaJobNote) = .empty,
        /// Room `notes` keeps for what is still to be noted.
        reserved: usize = 0,

        /// Takes the room for one job's number and for what became of it
        /// before it is submitted.
        fn reserve(self: *JobNotes) std.mem.Allocator.Error!void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try self.notes.ensureUnusedCapacity(std.heap.c_allocator, self.reserved + 2);
            self.reserved += 2;
        }

        /// Null when the gateway took no job: its room is free again.
        fn noteSubmitted(self: *JobNotes, id: ?agent.MediaJobId) void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.reserved -= if (id == null) 2 else 1;
                self.notes.appendAssumeCapacity(.{ .submitted = .{ .kind = self.kind, .id = id orelse return, .submitted_at_unix_ms = self.nowUnixMs() } });
            }
            if (self.notifier) |notifier| notifier.notify();
        }

        fn note(self: *JobNotes, value: product_task.MediaJobNote) void {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                // Only a second word about one job may find no room kept.
                if (self.reserved != 0) self.reserved -= 1 else self.notes.ensureUnusedCapacity(std.heap.c_allocator, 1) catch return;
                self.notes.appendAssumeCapacity(value);
            }
            if (self.notifier) |notifier| notifier.notify();
        }

        fn take(self: *JobNotes) ?product_task.MediaJobNote {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return if (self.notes.items.len == 0) null else self.notes.orderedRemove(0);
        }

        fn nowUnixMs(self: *const JobNotes) u64 {
            return Clock.unixSeconds(self.io) * std.time.ms_per_s;
        }

        fn deinit(self: *JobNotes) void {
            self.notes.deinit(std.heap.c_allocator);
        }
    };

    const ImageOwner = MediaOwner(image_output.Output);
    const JobOwner = MediaOwner(media_job_output.Output);

    fn prepareImageRun(context: *anyopaque, workspace: product_workspace.TaskAuthority) ?product_task.OwnedImageExecution {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        const transport = self.completion_transport orelse return null;
        var prepared = self.prepareMedia(.image) orelse return null;
        defer prepared.candidate.deinit();
        const allocator = std.heap.c_allocator;
        const output = image_output.Output.init(allocator, self.io, self.main_thread_id, workspace) catch return null;
        const owner = ImageOwner.create(self, output, transport) orelse return null;
        var result: product_task.OwnedImageExecution = .{
            .candidate = prepared.candidate.take(),
            .transport = owner.transport(),
            .output = owner.output.port(),
            .output_owner = owner,
            .release_output_fn = ImageOwner.release,
        };
        result.enableCredentialRenewal(allocator, self.io, prepared.generation) catch {
            result.deinit();
            return null;
        };
        owner.follow(&result.authorization);
        return result;
    }

    fn prepareVideoRun(context: *anyopaque, workspace: product_workspace.TaskAuthority) ?product_task.OwnedMediaJobExecution {
        return prepareJobRun(@ptrCast(@alignCast(context)), .video, media_job_output.videos, workspace);
    }

    fn prepareAudioRun(context: *anyopaque, workspace: product_workspace.TaskAuthority) ?product_task.OwnedMediaJobExecution {
        return prepareJobRun(@ptrCast(@alignCast(context)), .audio, media_job_output.audio, workspace);
    }

    fn prepareJobRun(self: *Coordinator, kind: models_contract.MediaKind, place: media_job_output.Place, workspace: product_workspace.TaskAuthority) ?product_task.OwnedMediaJobExecution {
        const transport = self.completion_transport orelse return null;
        var prepared = self.prepareMedia(kind) orelse return null;
        defer prepared.candidate.deinit();
        const allocator = std.heap.c_allocator;
        const output = media_job_output.Output.init(allocator, self.io, self.main_thread_id, workspace, place, self.clock) catch return null;
        const owner = JobOwner.create(self, output, transport) orelse return null;
        owner.jobs = .{ .io = self.io, .kind = if (kind == .video) .video else .audio, .notifier = self.probe_notifier };
        var result: product_task.OwnedMediaJobExecution = .{
            .candidate = prepared.candidate.take(),
            .transport = owner.transport(),
            .output = owner.jobOutput(),
            .release_output_fn = JobOwner.release,
            .take_note_fn = JobOwner.takeJobNote,
        };
        result.authorization.enable(allocator, self.io, result.candidate.input().bearer, prepared.generation) catch {
            result.deinit();
            return null;
        };
        owner.follow(&result.authorization);
        return result;
    }

    pub fn mediaFetchPreparation(self: *Coordinator) control_ports.MediaFetchPreparation {
        return .{ .context = self, .prepare_fn = prepareMediaFetch };
    }

    /// Fetching reads fixed addresses with the credential of this moment; no
    /// model is chosen, so it needs no catalog.
    fn prepareMediaFetch(context: *anyopaque, kind: agent.MediaJobKind, workspace: product_workspace.TaskAuthority) ?control_ports.MediaFetch {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        self.assertMainThread();
        const transport = self.completion_transport orelse return null;
        var lease = (self.credentials.take() catch return null) orelse return null;
        defer lease.deinit();
        const allocator = std.heap.c_allocator;
        const output = media_job_output.Output.init(allocator, self.io, self.main_thread_id, workspace, switch (kind) {
            .video => media_job_output.videos,
            .audio => media_job_output.audio,
        }, self.clock) catch return null;
        const owner = JobOwner.create(self, output, transport) orelse return null;
        owner.credentials.enable(allocator, self.io, lease.access_token, lease.authorization_generation) catch {
            JobOwner.release(owner);
            return null;
        };
        owner.follow(&owner.credentials);
        return .{
            .input = .{
                .endpoint = switch (kind) {
                    .video => models_contract.metask_videos_url,
                    .audio => models_contract.metask_audio_generations_url,
                },
                .source = models_contract.metask_source_id,
                .credential = owner.credentials.reader().?,
                .transport = owner.transport(),
                .output = owner.jobOutput(),
            },
            .credential_generation = lease.authorization_generation,
            .context = owner,
            .release_fn = JobOwner.release,
        };
    }

    fn submitCommand(
        context: *anyopaque,
        command: models_contract.CustomProviderCommand,
    ) models_contract.CommandResult {
        const self: *Coordinator = @ptrCast(@alignCast(context));
        self.assertMainThread();
        if (command == .test_model)
            return self.startProbe(command.test_model);
        return self.management.submitCustomProviderCommand(command);
    }

    fn startProbe(
        self: *Coordinator,
        command: models_contract.CustomModelTestCommand,
    ) models_contract.CommandResult {
        const notifier = self.probe_notifier orelse
            return .rejected(.test_unavailable);
        const completion_transport = self.completion_transport orelse
            return .rejected(.test_unavailable);
        if (self.probe_job != null)
            return .rejected(.operation_in_progress);
        const job = ProbeJob.create(
            std.heap.c_allocator,
            self.io,
            completion_transport,
            notifier,
            command,
        ) catch return .rejected(.local_resource_exhausted);
        var execution = switch (self.management.beginCustomProviderProbe(
            job.command(),
        )) {
            .ready => |value| value,
            .rejected => |error_code| {
                job.deinit();
                return .rejected(error_code);
            },
        };
        job.installExecution(&execution);
        job.start() catch |err| {
            _ = self.management.completeCustomModelTest(job.command(), .{ .failed = .{ .reason = .not_started, .err = err } });
            job.deinit();
            return .rejected(.local_resource_exhausted);
        };
        self.probe_job = job;
        return .acceptedResult();
    }

    pub fn start(
        self: *Coordinator,
        files: models_ports.Files,
        vault: models_ports.CredentialVault,
    ) void {
        self.assertMainThread();
        self.management.startCustomProviders(files, vault) catch
            self.management.startCustomProvidersUnavailable();
    }

    pub fn startUnavailable(self: *Coordinator) void {
        self.assertMainThread();
        self.management.startCustomProvidersUnavailable();
    }

    /// A request for an account no longer followed is only cancelled:
    /// waiting for it here would hold the main thread for as long as the
    /// network does. It keeps the slot until it ends, and `drain` hands
    /// Models what it brings, which Models discards by its number.
    fn cancelCatalog(self: *Coordinator) void {
        const job = self.catalog_job orelse return;
        job.cancel();
    }

    fn nowMs(self: *const Coordinator) u64 {
        const host = self.host orelse return 0;
        return host.now_ns_fn(host.context) / std.time.ns_per_ms;
    }

    /// Follows the authorization an Account publication leaves. Models
    /// keeps the catalog for the account and decides whether anything is
    /// due; a new credential for the same account asks for nothing here.
    pub fn follow(self: *Coordinator, authorization: account_contract.Authorization) void {
        self.assertMainThread();
        switch (authorization) {
            .checking, .recovering => {},
            .signed_out => if (self.management.followMetaskPrincipal(null, 0).dropped) self.cancelCatalog(),
            .available => |current| if (self.management.followMetaskPrincipal(current.account_id, current.generation).dropped) self.cancelCatalog(),
        }
        self.load.follow(authorization);
        self.ratios.follow(authorization);
        self.reconcile();
    }

    /// Reads what the gateway says of the models now, for the account signed
    /// in. One request of a fact runs at a time: a read while it does is
    /// answered by it. The caller settles a read it replaces; only the newest
    /// is answered.
    pub fn readModelLoad(self: *Coordinator, read: models_contract.MenuSink(.load)) void {
        self.assertMainThread();
        self.load.begin(self, read);
    }

    pub fn readModelRatios(self: *Coordinator, read: models_contract.MenuSink(.ratio)) void {
        self.assertMainThread();
        self.ratios.begin(self, read);
    }

    pub fn refreshCatalog(self: *Coordinator) models_contract.CommandResult {
        self.assertMainThread();
        const result = self.requestCatalog(.user);
        self.reconcile();
        return result;
    }

    /// One catalog request, when Models finds it due or the person asks.
    /// The person asking while one is underway makes it theirs.
    fn requestCatalog(self: *Coordinator, kind: models_contract.CatalogRequestKind) models_contract.CommandResult {
        if (self.catalog_job != null) {
            if (kind == .due) return .rejected(.operation_in_progress);
            _ = self.management.joinMetaskCatalogRequest();
            return .acceptedResult();
        }
        const now = self.nowMs();
        var lease: ?account_contract.OwnedAuthorizationLease = null;
        defer if (lease) |*value| value.deinit();
        const credential: models_contract.CatalogCredential = if (self.credentials.take()) |taken| credential: {
            lease = taken;
            const value = if (lease) |*held| held else break :credential .unavailable;
            break :credential .{ .ready = .{ .principal_ref = value.principal_ref, .generation = value.authorization_generation } };
        } else |_| .exhausted;
        const id = switch (self.management.beginMetaskCatalogRequest(kind, credential, now).outcome) {
            .started => |value| value,
            .skipped => return .acceptedResult(),
            .rejected => |error_code| return .rejected(managementError(error_code)),
        };
        const notifier = self.probe_notifier orelse {
            _ = self.management.failMetaskCatalogRequest(id, .{ .code = .catalog_unavailable, .retryable = false }, now);
            return .rejected(.catalog_unavailable);
        };
        const job = CatalogJob.create(std.heap.c_allocator, self.io, self.metask_transport, notifier, &lease.?) catch {
            _ = self.management.failMetaskCatalogRequest(id, .{ .code = .local_resource_exhausted, .retryable = false }, now);
            return .rejected(.local_resource_exhausted);
        };
        job.request_id = id;
        job.unauthorized = self.unauthorized;
        job.start() catch {
            _ = self.management.failMetaskCatalogRequest(id, .{ .code = .local_resource_exhausted, .retryable = false }, now);
            job.deinit();
            return .rejected(.local_resource_exhausted);
        };
        self.catalog_job = job;
        return .acceptedResult();
    }

    /// Sends what Models finds due, then arms the one timer for the next
    /// time Models names. Any wake passes here, so a timer that ran late or
    /// slept through a suspend changes only when, never whether.
    fn reconcile(self: *Coordinator) void {
        // Without a timer only what is due at once is sent: a load, never a
        // retry or a beat.
        if (self.catalog_job == null and self.management.metaskCatalogDue(self.nowMs())) _ = self.requestCatalog(.due);
        const host = self.host orelse return;
        // A request underway wakes the drain when it lands.
        if (self.catalog_job != null) return host.cancel_timer_fn(host.context, timer_id) catch {};
        const at = self.management.metaskCatalogNext() orelse return host.cancel_timer_fn(host.context, timer_id) catch {};
        const wait_ms = @max(1, at -| self.nowMs());
        host.start_timer_fn(host.context, timer_id, wait_ms *| std.time.ns_per_ms, false) catch {};
    }

    pub fn onTimer(self: *Coordinator) void {
        self.assertMainThread();
        self.reconcile();
    }

    pub fn drain(self: *Coordinator) void {
        self.assertMainThread();
        self.load.drain(self);
        self.ratios.drain(self);
        if (self.catalog_job) |job| {
            if (job.finished.load(.acquire)) {
                job.join();
                const now = self.nowMs();
                // A job another account superseded was cancelled when that
                // commit was followed; Models no longer knows its number.
                if (job.completion) |*completion| {
                    var completion_port = completion.ownedPort();
                    _ = self.management.completeMetaskCatalogRequest(job.request_id, &completion_port, now);
                    job.completion = null;
                } else {
                    _ = self.management.failMetaskCatalogRequest(job.request_id, job.failure, now);
                }
                self.catalog_job = null;
                job.deinit();
                self.reconcile();
            }
        }
        if (self.probe_job) |job| {
            if (!job.finished.load(.acquire)) return;
            job.join();
            _ = self.management.completeCustomModelTest(
                job.command(),
                job.result,
            );
            self.probe_job = null;
            job.deinit();
        }
    }

    pub fn shutdown(self: *Coordinator) void {
        self.assertMainThread();
        if (self.host) |host| host.cancel_timer_fn(host.context, timer_id) catch {};
        self.host = null;
        if (self.catalog_job) |job| {
            job.cancel();
            job.join();
            job.deinit();
            self.catalog_job = null;
        }
        self.load.shutdown();
        self.ratios.shutdown();
        if (self.probe_job) |job| {
            job.cancel();
            job.join();
            self.drain();
        }
        self.management.stopCustomProviders();
    }

    fn assertMainThread(self: *const Coordinator) void {
        std.debug.assert(std.Thread.getCurrentId() == self.main_thread_id);
    }
};

fn managementError(error_code: models_contract.ModelsError) models_contract.ManagementError {
    return switch (error_code) {
        .none => unreachable,
        .authorization_unavailable => .authorization_unavailable,
        .persistence_unavailable => .persistence_unavailable,
        .operation_in_progress => .operation_in_progress,
        .local_resource_exhausted => .local_resource_exhausted,
        .catalog_unavailable,
        .account_suspended,
        .catalog_invalid,
        .catalog_too_large,
        .no_models,
        => .catalog_unavailable,
    };
}

test "a catalog refused for its token is worth a second try, one refused for the account is not" {
    const Fixture = struct {
        status: u16,
        failed: ?models_contract.CatalogFailure = null,
        reported: ?u64 = null,

        fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, "account-catalog", "catalog-access", 3) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => unreachable,
            };
        }
        fn begin(_: *anyopaque, kind: models_contract.CatalogRequestKind, credential: models_contract.CatalogCredential, _: u64) models_contract.CatalogRequestStart {
            std.debug.assert(kind == .user);
            std.testing.expectEqualStrings("account-catalog", credential.ready.principal_ref) catch unreachable;
            std.testing.expectEqual(@as(u64, 3), credential.ready.generation) catch unreachable;
            return .{ .outcome = .{ .started = 1 }, .changed = true };
        }
        fn fail(context: *anyopaque, id: u64, failure: models_contract.CatalogFailure, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(id == 1);
            self.failed = failure;
            return true;
        }
        fn modelsHttp(context: *anyopaque, _: metask_transport.Request, _: []u8) metask_transport.TransportError!metask_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .status = self.status, .body = "", .request_id = metask_transport.RequestId.init("gw-catalog") };
        }
        fn notDue(_: *anyopaque, _: u64) bool {
            return false;
        }
        fn notify(_: *anyopaque) void {}
        fn report(context: *anyopaque, generation: u64, kind: account_contract.Unauthorized, _: account_contract.CredentialConsumer) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(kind == .other);
            self.reported = generation;
        }
    };
    for ([_]u16{ 401, 403 }) |status| {
        var fixture: Fixture = .{ .status = status };
        var management: control_ports.ModelsManagement = undefined;
        management.context = &fixture;
        management.begin_metask_catalog_request_fn = Fixture.begin;
        management.fail_metask_catalog_request_fn = Fixture.fail;
        management.metask_catalog_due_fn = Fixture.notDue;
        var coordinator = Coordinator.init(.{ .context = &fixture, .take_fn = Fixture.take }, .{ .context = &fixture, .perform_fn = Fixture.modelsHttp }, management, std.Thread.getCurrentId(), std.testing.io);
        coordinator.setProbeNotifier(.{ .context = &fixture, .notify_fn = Fixture.notify });
        coordinator.setUnauthorizedReport(.{ .context = &fixture, .report_fn = Fixture.report });
        try std.testing.expect(coordinator.refreshCatalog().accepted);
        while (!coordinator.catalog_job.?.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        coordinator.drain();
        // Neither ends the login here; only Account may. Whether and when
        // to try again is Models' to decide from its classification.
        try std.testing.expectEqual(@as(models_contract.ModelsError, if (status == 401) .catalog_unavailable else .account_suspended), fixture.failed.?.code);
        try std.testing.expectEqual(status == 401, fixture.failed.?.retryable);
        try std.testing.expectEqualStrings("gw-catalog", fixture.failed.?.http.request_id.?.bytes());
        // Account hears of the refused token, with the generation it was.
        try std.testing.expectEqual(@as(?u64, if (status == 401) 3 else null), fixture.reported);
    }
}

test "the catalog timer runs only when Models names a time, and a renewal asks for nothing" {
    const Fixture = struct {
        now_ms: u64 = 1_000,
        next: ?u64 = null,
        followed: usize = 0,
        begun: usize = 0,
        joined: usize = 0,
        settled: usize = 0,
        armed_ms: ?u64 = null,
        hold: std.atomic.Value(bool) = .init(true),

        fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, "account-timer", "timer-access", 4) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => unreachable,
            };
        }
        fn follow(context: *anyopaque, principal: ?[]const u8, generation: u64) models_contract.MetaskFollow {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.testing.expectEqualStrings("account-timer", principal.?) catch unreachable;
            std.debug.assert(generation == 5);
            self.followed += 1;
            return .{ .changed = false, .dropped = false };
        }
        fn nextFn(context: *anyopaque) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.next;
        }
        fn due(context: *anyopaque, now_ms: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return now_ms >= (self.next orelse return false);
        }
        fn begin(context: *anyopaque, kind: models_contract.CatalogRequestKind, _: models_contract.CatalogCredential, _: u64) models_contract.CatalogRequestStart {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(kind == .due);
            self.begun += 1;
            self.next = null;
            return .{ .outcome = .{ .started = 1 }, .changed = false };
        }
        fn join(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.joined += 1;
            return true;
        }
        fn complete(context: *anyopaque, id: u64, completion: *models_ports.OwnedCatalogCompletion, now_ms: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(id == 1);
            completion.deinit();
            self.settled += 1;
            self.next = now_ms + models_metask.refresh_interval_ms;
            return false;
        }
        fn modelsHttp(context: *anyopaque, _: metask_transport.Request, output: []u8) metask_transport.TransportError!metask_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            while (self.hold.load(.acquire)) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch return error.NetworkFailed;
            const body = "{\"object\":\"list\",\"has_more\":false,\"data\":[]}";
            @memcpy(output[0..body.len], body);
            return .{ .status = 200, .body = output[0..body.len] };
        }
        fn notify(_: *anyopaque) void {}
        fn now(context: ?*anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return self.now_ms * std.time.ns_per_ms;
        }
        fn start(context: ?*anyopaque, id: u64, ns: u64, repeats: bool) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(id == timer_id and !repeats);
            self.armed_ms = ns / std.time.ns_per_ms;
        }
        fn cancel(context: ?*anyopaque, id: u64) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(id == timer_id);
            self.armed_ms = null;
        }
    };
    var fixture: Fixture = .{ .next = 6_000 };
    var management: control_ports.ModelsManagement = undefined;
    management.context = &fixture;
    management.follow_metask_principal_fn = Fixture.follow;
    management.metask_catalog_next_fn = Fixture.nextFn;
    management.metask_catalog_due_fn = Fixture.due;
    management.begin_metask_catalog_request_fn = Fixture.begin;
    management.join_metask_catalog_request_fn = Fixture.join;
    management.complete_metask_catalog_request_fn = Fixture.complete;
    var coordinator = Coordinator.init(.{ .context = &fixture, .take_fn = Fixture.take }, .{ .context = &fixture, .perform_fn = Fixture.modelsHttp }, management, std.Thread.getCurrentId(), std.testing.io);
    coordinator.setProbeNotifier(.{ .context = &fixture, .notify_fn = Fixture.notify });
    coordinator.setHost(.{ .context = &fixture, .now_ns_fn = Fixture.now, .start_timer_fn = Fixture.start, .cancel_timer_fn = Fixture.cancel });
    // A renewal is followed, and asks for nothing: Models names no time
    // before its own, so the timer waits for that.
    coordinator.follow(.{ .available = .{ .account_id = "account-timer", .generation = 5 } });
    try std.testing.expectEqual(@as(usize, 1), fixture.followed);
    try std.testing.expectEqual(@as(usize, 0), fixture.begun);
    try std.testing.expectEqual(@as(?u64, 5_000), fixture.armed_ms);
    // Early, a timer sends nothing; at the time Models named, it sends once.
    fixture.now_ms = 5_999;
    coordinator.onTimer();
    try std.testing.expectEqual(@as(usize, 0), fixture.begun);
    fixture.now_ms = 6_000;
    coordinator.onTimer();
    try std.testing.expectEqual(@as(usize, 1), fixture.begun);
    // No timer runs while the request does.
    try std.testing.expectEqual(@as(?u64, null), fixture.armed_ms);
    // The person asking meanwhile makes that request theirs; there is
    // still one.
    try std.testing.expect(coordinator.refreshCatalog().accepted);
    try std.testing.expectEqual(@as(usize, 1), fixture.joined);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun);
    fixture.hold.store(false, .release);
    while (!coordinator.catalog_job.?.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    coordinator.drain();
    try std.testing.expectEqual(@as(usize, 1), fixture.settled);
    try std.testing.expect(coordinator.catalog_job == null);
    try std.testing.expectEqual(@as(?u64, models_metask.refresh_interval_ms), fixture.armed_ms);
}

test "a catalog request takes a credential only when due, and goes with the account it was for" {
    const Fixture = struct {
        due_now: bool = false,
        dropped: bool = false,
        account: []const u8 = "account-drop",
        taken: usize = 0,
        begun: usize = 0,
        failed: ?u64 = null,
        cancelled: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),

        fn take(context: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.taken += 1;
            return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, self.account, "drop-access", 4) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => unreachable,
            };
        }
        fn follow(context: *anyopaque, _: ?[]const u8, _: u64) models_contract.MetaskFollow {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .changed = self.dropped, .dropped = self.dropped };
        }
        fn due(context: *anyopaque, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            return self.due_now;
        }
        fn begin(context: *anyopaque, _: models_contract.CatalogRequestKind, _: models_contract.CatalogCredential, _: u64) models_contract.CatalogRequestStart {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.begun += 1;
            self.due_now = false;
            return .{ .outcome = .{ .started = self.begun }, .changed = false };
        }
        fn fail(context: *anyopaque, id: u64, _: models_contract.CatalogFailure, _: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.failed = id;
            return false;
        }
        /// Underway until cancelled, then until let go (at most two seconds).
        fn modelsHttp(context: *anyopaque, request: metask_transport.Request, _: []u8) metask_transport.TransportError!metask_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(context));
            request.control.?.cancellation.wait();
            self.cancelled.store(true, .release);
            var waited: usize = 0;
            while (!self.released.load(.acquire) and waited < 2_000) : (waited += 1) std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch break;
            return error.Cancelled;
        }
        fn notify(_: *anyopaque) void {}
    };
    var fixture: Fixture = .{};
    var management: control_ports.ModelsManagement = undefined;
    management.context = &fixture;
    management.follow_metask_principal_fn = Fixture.follow;
    management.metask_catalog_due_fn = Fixture.due;
    management.begin_metask_catalog_request_fn = Fixture.begin;
    management.fail_metask_catalog_request_fn = Fixture.fail;
    var coordinator = Coordinator.init(.{ .context = &fixture, .take_fn = Fixture.take }, .{ .context = &fixture, .perform_fn = Fixture.modelsHttp }, management, std.Thread.getCurrentId(), std.testing.io);
    coordinator.setProbeNotifier(.{ .context = &fixture, .notify_fn = Fixture.notify });
    const available: account_contract.Authorization = .{ .available = .{ .account_id = "account-drop", .generation = 4 } };
    // Nothing due: no credential is taken, on a publication or a wake.
    coordinator.follow(available);
    coordinator.onTimer();
    try std.testing.expectEqual(@as(usize, 0), fixture.taken);
    try std.testing.expectEqual(@as(usize, 0), fixture.begun);
    fixture.due_now = true;
    coordinator.onTimer();
    try std.testing.expectEqual(@as(usize, 1), fixture.taken);
    try std.testing.expectEqual(@as(usize, 1), fixture.begun);
    // A publication that keeps the account leaves the request alone.
    coordinator.follow(available);
    try std.testing.expect(coordinator.catalog_job != null);
    try std.testing.expect(!fixture.cancelled.load(.acquire));
    // One that drops it cancels the request and returns without waiting
    // for it.
    fixture.dropped = true;
    coordinator.follow(.signed_out);
    try std.testing.expect(coordinator.catalog_job != null);
    try std.testing.expect(!coordinator.catalog_job.?.finished.load(.acquire));
    // The next account's due request waits while the old one holds the slot.
    fixture.dropped = false;
    fixture.account = "account-next";
    fixture.due_now = true;
    coordinator.follow(.{ .available = .{ .account_id = "account-next", .generation = 5 } });
    try std.testing.expectEqual(@as(usize, 1), fixture.begun);
    // Once it ends, Models hears its number and frees it, its credential
    // copy included; the due request then goes with the next account.
    fixture.released.store(true, .release);
    while (!coordinator.catalog_job.?.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    try std.testing.expect(fixture.cancelled.load(.acquire));
    coordinator.drain();
    try std.testing.expectEqual(@as(?u64, 1), fixture.failed);
    try std.testing.expectEqual(@as(u64, 2), coordinator.catalog_job.?.request_id);
    try std.testing.expectEqualStrings("account-next", coordinator.catalog_job.?.lease.principal_ref);
    // That one goes the same way, and leaves the slot empty.
    fixture.dropped = true;
    coordinator.follow(.signed_out);
    while (!coordinator.catalog_job.?.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    coordinator.drain();
    try std.testing.expect(coordinator.catalog_job == null);
    try std.testing.expectEqual(@as(usize, 2), fixture.taken);
}

/// The gateway's answers to the model menu, one request of a fact at a time,
/// each held until let go.
const MenuFixture = struct {
    account: ?[]const u8 = "account-load",
    status: u16 = 200,
    body: []const u8 = "{\"object\":\"list\",\"data\":[{\"model_id\":\"model-a\",\"level\":\"busy\"}]}",
    requests: std.atomic.Value(usize) = .init(0),
    release: std.Io.Event = .unset,
    ratio_status: u16 = 200,
    ratio_requests: std.atomic.Value(usize) = .init(0),
    ratio_release: std.Io.Event = .unset,
    /// Each ratio read's answer: its first number, or none learned.
    ratios: [8]?f64 = undefined,
    ratios_answered: usize = 0,
    /// The answers each load read got: how many models, or none learned.
    answers: [8]?usize = undefined,
    answered: usize = 0,
    last_level: ?models_contract.ModelLoadLevel = null,
    reported: ?account_contract.CredentialConsumer = null,
    failures: usize = 0,
    failure: ?models_contract.CatalogFailure = null,
    failed_fact: ?models_contract.MenuFact = null,

    fn take(context: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
        const self: *MenuFixture = @ptrCast(@alignCast(context));
        return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, self.account orelse return null, "load-access", 6) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }
    fn modelsHttp(context: *anyopaque, request: metask_transport.Request, output: []u8) metask_transport.TransportError!metask_transport.Response {
        const self: *MenuFixture = @ptrCast(@alignCast(context));
        if (request.kind == .model_ratios) {
            _ = self.ratio_requests.fetchAdd(1, .acq_rel);
            self.ratio_release.waitUncancelable(std.testing.io);
            if (request.control.?.cancellation.isCancelled()) return error.Cancelled;
            const body = "{\"models\":[{\"id\":\"model-a\",\"ratio\":0.84}]}";
            @memcpy(output[0..body.len], body);
            return .{ .status = self.ratio_status, .body = output[0..body.len] };
        }
        std.debug.assert(request.kind == .model_load);
        _ = self.requests.fetchAdd(1, .acq_rel);
        self.release.waitUncancelable(std.testing.io);
        if (request.control.?.cancellation.isCancelled()) return error.Cancelled;
        @memcpy(output[0..self.body.len], self.body);
        return .{ .status = self.status, .body = output[0..self.body.len] };
    }
    fn report(context: *anyopaque, generation: u64, _: account_contract.Unauthorized, consumer: account_contract.CredentialConsumer) void {
        const self: *MenuFixture = @ptrCast(@alignCast(context));
        std.debug.assert(generation == 6);
        self.reported = consumer;
    }
    fn answer(context: *anyopaque, models: ?[]const models_contract.ModelLoad) void {
        const self: *MenuFixture = @ptrCast(@alignCast(context));
        self.answers[self.answered] = if (models) |list| list.len else null;
        self.answered += 1;
        self.last_level = if (models) |list| if (list.len == 0) null else list[0].level else null;
    }
    fn answerRatios(context: *anyopaque, models: ?[]const models_contract.ModelRatio) void {
        const self: *MenuFixture = @ptrCast(@alignCast(context));
        self.ratios[self.ratios_answered] = if (models) |list| list[0].ratio else null;
        self.ratios_answered += 1;
    }
    fn record(context: *anyopaque, fact: models_contract.MenuFact, failure: models_contract.CatalogFailure) void {
        const self: *MenuFixture = @ptrCast(@alignCast(context));
        self.failed_fact = fact;
        self.failures += 1;
        self.failure = failure;
    }
    fn follow(_: *anyopaque, _: ?[]const u8, _: u64) models_contract.MetaskFollow {
        return .{ .changed = false, .dropped = false };
    }
    fn notDue(_: *anyopaque, _: u64) bool {
        return false;
    }
    fn stop(_: *anyopaque) void {}
    fn notify(_: *anyopaque) void {}

    fn coordinator(self: *MenuFixture) Coordinator {
        var management: control_ports.ModelsManagement = undefined;
        management.context = self;
        management.follow_metask_principal_fn = follow;
        management.metask_catalog_due_fn = notDue;
        management.record_menu_read_failure_fn = record;
        management.stop_custom_providers_fn = stop;
        var result = Coordinator.init(.{ .context = self, .take_fn = take }, .{ .context = self, .perform_fn = modelsHttp }, management, std.Thread.getCurrentId(), std.testing.io);
        result.setProbeNotifier(.{ .context = self, .notify_fn = notify });
        result.setUnauthorizedReport(.{ .context = self, .report_fn = report });
        return result;
    }
    fn sink(self: *MenuFixture) models_contract.MenuSink(.load) {
        return .{ .context = self, .answer_fn = answer };
    }
    fn ratioSink(self: *MenuFixture) models_contract.MenuSink(.ratio) {
        return .{ .context = self, .answer_fn = answerRatios };
    }
    /// Lets the request underway go and drains what it brought.
    fn settle(self: *MenuFixture, target: *Coordinator) !void {
        const job = target.load.job.?;
        self.release.set(std.testing.io);
        while (!job.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        self.release.reset();
        target.drain();
    }
    fn settleRatios(self: *MenuFixture, target: *Coordinator) !void {
        const job = target.ratios.job.?;
        self.ratio_release.set(std.testing.io);
        while (!job.finished.load(.acquire)) try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        self.ratio_release.reset();
        target.drain();
    }
};

test "a load read while one is underway is answered by it, and the next one asks again" {
    var fixture: MenuFixture = .{};
    var coordinator = fixture.coordinator();
    coordinator.readModelLoad(fixture.sink());
    // The menu closed and opened again before the answer: still one request,
    // and only the newest read is answered.
    coordinator.readModelLoad(fixture.sink());
    coordinator.drain();
    try std.testing.expectEqual(@as(usize, 0), fixture.answered);
    // A renewed token for the same account leaves the request alone.
    coordinator.follow(.{ .available = .{ .account_id = "account-load", .generation = 7 } });
    try fixture.settle(&coordinator);
    try std.testing.expectEqualSlices(?usize, &.{1}, fixture.answers[0..fixture.answered]);
    try std.testing.expectEqual(models_contract.ModelLoadLevel.busy, fixture.last_level.?);
    try std.testing.expectEqual(@as(usize, 1), fixture.requests.load(.acquire));
    // Nothing is kept: a later read is a new request.
    coordinator.readModelLoad(fixture.sink());
    fixture.body = "{\"object\":\"list\",\"data\":[]}";
    try fixture.settle(&coordinator);
    try std.testing.expectEqualSlices(?usize, &.{ 1, 0 }, fixture.answers[0..fixture.answered]);
    try std.testing.expectEqual(@as(usize, 2), fixture.requests.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), fixture.failures);
}

test "a load asked for one account is never answered for the next" {
    var fixture: MenuFixture = .{};
    var coordinator = fixture.coordinator();
    coordinator.readModelLoad(fixture.sink());
    // The switch answers the read at once and does not wait for the network.
    coordinator.follow(.{ .available = .{ .account_id = "account-next", .generation = 1 } });
    try std.testing.expectEqualSlices(?usize, &.{null}, fixture.answers[0..fixture.answered]);
    fixture.account = "account-next";
    // The next account's read waits for the cancelled request to end, and a
    // further publication of that account leaves it waiting.
    coordinator.readModelLoad(fixture.sink());
    coordinator.follow(.{ .available = .{ .account_id = "account-next", .generation = 2 } });
    try std.testing.expectEqual(@as(usize, 1), fixture.answered);
    try fixture.settle(&coordinator);
    try std.testing.expectEqual(@as(usize, 1), fixture.answered);
    try std.testing.expectEqualStrings("account-next", coordinator.load.job.?.account);
    try fixture.settle(&coordinator);
    try std.testing.expectEqualSlices(?usize, &.{ null, 1 }, fixture.answers[0..fixture.answered]);
    // Signing out ends one the same way. None of this is a failure.
    coordinator.readModelLoad(fixture.sink());
    coordinator.follow(.signed_out);
    try std.testing.expectEqualSlices(?usize, &.{ null, 1, null }, fixture.answers[0..fixture.answered]);
    try fixture.settle(&coordinator);
    try std.testing.expect(coordinator.load.job == null);
    try std.testing.expectEqual(@as(usize, 3), fixture.answered);
    try std.testing.expectEqual(@as(usize, 0), fixture.failures);
    // Nobody signed in: no request at all.
    fixture.account = null;
    coordinator.readModelLoad(fixture.sink());
    try std.testing.expectEqualSlices(?usize, &.{ null, 1, null, null }, fixture.answers[0..fixture.answered]);
    try std.testing.expectEqual(@as(usize, 3), fixture.requests.load(.acquire));
}

test "a load that fails is asked for once, recorded once, and tells Account of a refused token" {
    for ([_]struct { u16, []const u8, models_contract.CatalogError }{
        .{ 401, "{\"error\":{\"code\":\"token_expired\"}}", error.Unauthorized },
        .{ 403, "{\"error\":{\"code\":\"account_suspended\"}}", error.Forbidden },
        .{ 503, "", error.ServiceUnavailable },
        .{ 200, "{\"object\":\"list\"", error.ProtocolInvalid },
    }) |case| {
        var fixture: MenuFixture = .{ .status = case[0], .body = case[1] };
        var coordinator = fixture.coordinator();
        coordinator.readModelLoad(fixture.sink());
        try fixture.settle(&coordinator);
        try std.testing.expectEqualSlices(?usize, &.{null}, fixture.answers[0..fixture.answered]);
        try std.testing.expect(coordinator.load.job == null);
        try std.testing.expectEqual(@as(usize, 1), fixture.requests.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), fixture.failures);
        try std.testing.expectEqual(case[2], fixture.failure.?.cause.?);
        try std.testing.expectEqual(@as(?u16, case[0]), fixture.failure.?.http.http_status);
        try std.testing.expectEqual(@as(?account_contract.CredentialConsumer, if (case[0] == 401) .model_load else null), fixture.reported);
    }
    // Closing with a request underway joins it and answers nobody.
    var fixture: MenuFixture = .{};
    var coordinator = fixture.coordinator();
    coordinator.readModelLoad(fixture.sink());
    fixture.release.set(std.testing.io);
    coordinator.shutdown();
    try std.testing.expect(coordinator.load.job == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.answered);
}

test "the load and the ratios are asked, answered and failed apart, and one account change voids both" {
    var fixture: MenuFixture = .{};
    var coordinator = fixture.coordinator();
    coordinator.readModelLoad(fixture.sink());
    coordinator.readModelRatios(fixture.ratioSink());
    // Neither waits for the other: the ratios land while the load is out.
    try fixture.settleRatios(&coordinator);
    try std.testing.expectEqualSlices(?f64, &.{0.84}, fixture.ratios[0..fixture.ratios_answered]);
    try std.testing.expectEqual(@as(usize, 0), fixture.answered);
    // One failing leaves the other as it is, and is recorded by its own name.
    fixture.ratio_status = 503;
    coordinator.readModelRatios(fixture.ratioSink());
    try fixture.settleRatios(&coordinator);
    try std.testing.expectEqualSlices(?f64, &.{ 0.84, null }, fixture.ratios[0..fixture.ratios_answered]);
    try std.testing.expectEqual(models_contract.MenuFact.ratio, fixture.failed_fact.?);
    try std.testing.expectEqual(models_contract.CatalogError.ServiceUnavailable, fixture.failure.?.cause.?);
    try fixture.settle(&coordinator);
    try std.testing.expectEqualSlices(?usize, &.{1}, fixture.answers[0..fixture.answered]);
    try std.testing.expectEqual(@as(usize, 1), fixture.failures);
    // A refused token tells Account who sent it.
    fixture.ratio_status = 401;
    coordinator.readModelRatios(fixture.ratioSink());
    try fixture.settleRatios(&coordinator);
    try std.testing.expectEqual(account_contract.CredentialConsumer.model_ratios, fixture.reported.?);
    // Another account, or none, answers both reads at once.
    fixture.ratio_status = 200;
    for ([_]account_contract.Authorization{ .{ .available = .{ .account_id = "account-next", .generation = 1 } }, .signed_out }) |next| {
        fixture.answered = 0;
        fixture.ratios_answered = 0;
        coordinator.readModelLoad(fixture.sink());
        coordinator.readModelRatios(fixture.ratioSink());
        coordinator.follow(next);
        try std.testing.expectEqualSlices(?usize, &.{null}, fixture.answers[0..fixture.answered]);
        try std.testing.expectEqualSlices(?f64, &.{null}, fixture.ratios[0..fixture.ratios_answered]);
        try fixture.settle(&coordinator);
        try fixture.settleRatios(&coordinator);
        try std.testing.expect(coordinator.load.job == null and coordinator.ratios.job == null);
        try std.testing.expectEqual(@as(usize, 1), fixture.ratios_answered);
    }
    // Closing joins both requests and answers nobody.
    coordinator.readModelLoad(fixture.sink());
    coordinator.readModelRatios(fixture.ratioSink());
    fixture.release.set(std.testing.io);
    fixture.ratio_release.set(std.testing.io);
    coordinator.shutdown();
    try std.testing.expect(coordinator.load.job == null and coordinator.ratios.job == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.ratios_answered);
}

test "a media request refused for its token tells Account the generation it sends" {
    const Fixture = struct {
        status: u16 = 401,
        reported: ?u64 = null,
        const Stub = struct {
            fn deinit(_: *Stub) void {}
        };
        fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            return null;
        }
        fn modelsHttp(_: *anyopaque, _: metask_transport.Request, _: []u8) metask_transport.TransportError!metask_transport.Response {
            return error.ProtocolFailed;
        }
        fn media(context: ?*anyopaque, _: agent.CompletionHttpRequest, _: *const agent.CompletionCancellation, _: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            return .{ .status = self.status, .body = "" };
        }
        fn report(context: *anyopaque, generation: u64, kind: account_contract.Unauthorized, _: account_contract.CredentialConsumer) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(kind == .other);
            self.reported = generation;
        }
    };
    var fixture: Fixture = .{};
    var management: control_ports.ModelsManagement = undefined;
    management.context = &fixture;
    var coordinator = Coordinator.init(.{ .context = &fixture, .take_fn = Fixture.take }, .{ .context = &fixture, .perform_fn = Fixture.modelsHttp }, management, std.Thread.getCurrentId(), std.testing.io);
    coordinator.setUnauthorizedReport(.{ .context = &fixture, .report_fn = Fixture.report });
    const Owner = Coordinator.MediaOwner(Fixture.Stub);
    const owner = Owner.create(&coordinator, .{}, .{ .context = &fixture, .perform_fn = Fixture.media }).?;
    defer Owner.release(owner);
    var credentials: product_task.MediaCredentials = .{};
    try credentials.enable(std.testing.allocator, std.testing.io, "token-a", 7);
    defer credentials.source.?.release();
    owner.follow(&credentials);
    var cancellation: agent.CompletionCancellation = .{};
    var buffer: [8]u8 = undefined;
    for ([_]u16{ 200, 401 }) |status| {
        fixture.status = status;
        const response = try owner.transport().perform(.{ .url = "https://www.metask-ai.com/v1/images/generations", .headers = &.{.{ .name = "Authorization", .value = "Bearer token", .sensitive = true }}, .body = "", .connect_timeout_ms = 1000, .idle_timeout_ms = 1000, .source = "metask" }, &cancellation, &buffer);
        // The answer itself goes on unchanged.
        try std.testing.expectEqual(status, response.status);
        try std.testing.expectEqual(@as(?u64, if (status == 401) 7 else null), fixture.reported);
    }
    // A generated file's own server is sent no token: what it refuses is the
    // address, and says nothing of the account.
    fixture.reported = null;
    const refused = try owner.transport().perform(.{ .url = "https://files.example.test/a.mp3?signature=s", .method = .get, .headers = &.{}, .body = "", .connect_timeout_ms = 1000, .idle_timeout_ms = 1000, .source = "metask" }, &cancellation, &buffer);
    try std.testing.expectEqual(@as(u16, 401), refused.status);
    try std.testing.expectEqual(@as(?u64, null), fixture.reported);
    // Renewed, the Run sends the next generation's token, and that is the
    // generation refused.
    credentials.source.?.replaceAt("token-b", 8);
    _ = try owner.transport().perform(.{ .url = "https://www.metask-ai.com/v1/images/generations", .headers = &.{.{ .name = "Authorization", .value = "Bearer token", .sensitive = true }}, .body = "", .connect_timeout_ms = 1000, .idle_timeout_ms = 1000, .source = "metask" }, &cancellation, &buffer);
    try std.testing.expectEqual(@as(?u64, 8), fixture.reported);
}

test "image Run preparation renews from the candidate's own generation and freezes owned output authority" {
    const Fixture = struct {
        available: bool = false,
        reject: bool = false,
        calls: usize = 0,
        token: []const u8 = "image-access-a",
        generation: u64 = 3,
        model: []const u8 = "image-model-a",

        fn take(_: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            @panic("Models reads the credential for an image itself");
        }
        fn prepare(context: *anyopaque, kind: models_contract.MediaKind) models_contract.MediaPreparation {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(kind == .image);
            if (!self.available) return .{ .rejected = .model_not_found };
            self.calls += 1;
            if (self.reject) return .{ .rejected = .generation_mismatch };
            var candidate = models_contract.OwnedMediaCandidate.copy(std.testing.allocator, .image, self.model, self.token, 7) catch unreachable;
            candidate.credential_generation = self.generation;
            return .{ .ready = candidate };
        }
        fn modelsHttp(_: *anyopaque, _: metask_transport.Request, _: []u8) metask_transport.TransportError!metask_transport.Response {
            @panic("image preparation must not refresh the catalog");
        }
        fn imageHttp(_: ?*anyopaque, _: agent.CompletionHttpRequest, _: *const agent.CompletionCancellation, _: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
            @panic("image preparation must not generate or reserve a file");
        }
    };
    var fixture: Fixture = .{};
    // This unit observes only the image management method; catalog and
    // selection behavior are tested against the real Models owner.
    var management: control_ports.ModelsManagement = undefined;
    management.context = &fixture;
    management.prepare_media_candidate_fn = Fixture.prepare;
    var coordinator = Coordinator.init(.{ .context = &fixture, .take_fn = Fixture.take }, .{ .context = &fixture, .perform_fn = Fixture.modelsHttp }, management, std.Thread.getCurrentId(), std.testing.io);
    coordinator.setCompletionTransport(.{ .perform_fn = Fixture.imageHttp });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root);
    const authority: product_workspace.TaskAuthority = .{ .id = 5, .epoch = 2, .kind = .manual, .canonical_root = root[0..root_len], .trust = .explicitly_trusted };
    const port = coordinator.imageRunPreparation();
    try std.testing.expect(port.prepare(authority) == null);
    fixture.available = true;
    var first = port.prepare(authority).?;
    defer first.deinit();
    try std.testing.expectEqualStrings(models_contract.metask_images_generations_url, first.input().binding.endpoint);
    try std.testing.expectEqualStrings("image-model-a", first.input().binding.model);
    try std.testing.expectEqualStrings("image-access-a", first.input().binding.credential);
    // Renewal starts from the generation the candidate's credential has.
    try std.testing.expectEqual(@as(u64, 3), first.authorization.generation);
    const owner: *Coordinator.ImageOwner = @ptrCast(@alignCast(first.output_owner));
    @memset(root[0..root_len], 'x');
    try std.testing.expect(!std.mem.eql(u8, root[0..root_len], owner.output.root));
    fixture.token = "image-access-b";
    fixture.generation = 4;
    fixture.model = "image-model-b";
    _ = try tmp.dir.realPath(std.testing.io, &root);
    var second = port.prepare(authority).?;
    defer second.deinit();
    try std.testing.expectEqualStrings("image-access-b", second.input().binding.credential);
    try std.testing.expectEqualStrings("image-model-b", second.input().binding.model);
    try std.testing.expectEqual(@as(u64, 4), second.authorization.generation);
    try std.testing.expectEqualStrings("image-access-a", first.input().binding.credential);
    fixture.reject = true;
    try std.testing.expect(port.prepare(authority) == null);
    fixture.available = false;
    try std.testing.expect(port.prepare(authority) == null);
    try std.testing.expectEqual(@as(usize, 3), fixture.calls);
}

test "a video Run's jobs are noted as the gateway takes and ends them, and one is fetched without a catalog" {
    const Fixture = struct {
        signed_in: bool = true,
        status: u16 = 200,
        body: []const u8 = "",
        wakes: usize = 0,
        sent: [96]u8 = undefined,
        sent_len: usize = 0,

        fn take(context: *anyopaque) std.mem.Allocator.Error!?account_contract.OwnedAuthorizationLease {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!self.signed_in) return null;
            return account_contract.OwnedAuthorizationLease.init(std.testing.allocator, "account-a", "access-now", 5) catch unreachable;
        }
        fn prepare(_: *anyopaque, kind: models_contract.MediaKind) models_contract.MediaPreparation {
            std.debug.assert(kind == .video);
            var candidate = models_contract.OwnedMediaCandidate.copy(std.testing.allocator, .video, "video-model", "access-then", 7) catch unreachable;
            candidate.credential_generation = 4;
            return .{ .ready = candidate };
        }
        fn modelsHttp(_: *anyopaque, _: metask_transport.Request, _: []u8) metask_transport.TransportError!metask_transport.Response {
            @panic("no catalog is read");
        }
        fn media(context: ?*anyopaque, request: agent.CompletionHttpRequest, _: *const agent.CompletionCancellation, _: []u8) agent.CompletionTransportError!agent.CompletionTransportResponse {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.sent_len = (std.fmt.bufPrint(&self.sent, "{t} {s}", .{ request.method, request.url }) catch unreachable).len;
            return .{ .status = self.status, .body = self.body };
        }
        fn wake(context: *anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(context))).wakes += 1;
        }
    };
    const io = std.testing.io;
    var fixture: Fixture = .{};
    var management: control_ports.ModelsManagement = undefined;
    management.context = &fixture;
    management.prepare_media_candidate_fn = Fixture.prepare;
    // Another thread's id: what a worker does here runs on this one.
    var coordinator = Coordinator.init(.{ .context = &fixture, .take_fn = Fixture.take }, .{ .context = &fixture, .perform_fn = Fixture.modelsHttp }, management, std.Thread.getCurrentId(), io);
    coordinator.setCompletionTransport(.{ .context = &fixture, .perform_fn = Fixture.media });
    coordinator.setProbeNotifier(.{ .context = &fixture, .notify_fn = Fixture.wake });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const authority: product_workspace.TaskAuthority = .{ .id = 5, .epoch = 2, .kind = .manual, .canonical_root = root[0..try tmp.dir.realPath(io, &root)], .trust = .explicitly_trusted };
    var run = coordinator.videoRunPreparation().prepare(authority).?;
    defer run.deinit();
    const owner: *Coordinator.JobOwner = @ptrCast(@alignCast(run.output.context));
    var cancellation: agent.CompletionCancellation = .{};
    const request: agent.CompletionHttpRequest = .{ .url = models_contract.metask_videos_url, .headers = &.{}, .body = "{}", .connect_timeout_ms = 1, .idle_timeout_ms = 1, .source = "metask" };
    var query = request;
    query.method = .get;
    query.body = "";
    // Only an accepted submission is a job of the Run's.
    for ([_]struct { u16, []const u8, agent.CompletionHttpRequest }{
        .{ 429, "{\"id\":\"vid_0\",\"status\":\"queued\"}", request },
        .{ 200, "{\"id\":\"vid_0\",\"status\":\"failed\"}", request },
        .{ 200, "{\"id\":\"vid_1\",\"status\":\"queued\"}", query },
    }) |answer| {
        fixture.status, fixture.body = .{ answer[0], answer[1] };
        _ = try run.transport.perform(answer[2], &cancellation, &.{});
        try std.testing.expect(run.takeNote() == null and fixture.wakes == 0);
    }
    fixture.body = "{\"id\":\"vid_1\",\"status\":\"queued\"}";
    _ = try run.transport.perform(request, &cancellation, &.{});
    try std.testing.expectEqual(@as(usize, 1), fixture.wakes);
    const submitted = run.takeNote().?.submitted;
    try std.testing.expectEqualStrings("vid_1", submitted.id.view());
    try std.testing.expect(submitted.kind == .video and !submitted.lost and submitted.submitted_at_unix_ms > 1_700_000_000_000);
    try std.testing.expect(run.takeNote() == null);
    // A saved file is noted with its path, one refused or not to be written
    // as the job's end; a stop, or a connection that broke, decides nothing.
    owner.output.main_thread_id = 0;
    cancellation.request();
    var stopped: std.Io.Reader = .fixed("sixteen bytes or more");
    try std.testing.expect(run.output.commit_fn(run.output.context, &submitted.id, &stopped, null, &cancellation).failed == .cancelled);
    try std.testing.expect(run.takeNote() == null);
    var going: agent.CompletionCancellation = .{};
    var file: std.Io.Reader = .fixed("sixteen bytes or more");
    const written = run.output.commit_fn(run.output.context, &submitted.id, &file, null, &going).saved;
    const noted = run.takeNote().?.saved;
    try std.testing.expectEqualStrings("vid_1", noted.id.view());
    try std.testing.expectEqualStrings(written.pathView(), noted.file.pathView());
    var short: std.Io.Reader = .fixed("short");
    try std.testing.expect(run.output.commit_fn(run.output.context, &submitted.id, &short, null, &going).failed == .invalid_response);
    try std.testing.expectEqualStrings("vid_1", run.takeNote().?.ended.view());
    _ = run.output.commit_fn(run.output.context, &submitted.id, null, null, &going);
    try std.testing.expectEqualStrings("vid_1", run.takeNote().?.ended.view());
    run.output.leave_fn.?(run.output.context, &submitted.id, .unanswered);
    const left = run.takeNote().?.left;
    try std.testing.expect(left.unanswered);
    try std.testing.expectEqualStrings("vid_1", left.id.view());
    try std.testing.expectEqual(@as(usize, 0), owner.jobs.?.reserved);

    // A fetch goes to the tool's own address with the credential of now.
    const preparation = coordinator.mediaFetchPreparation();
    var fetch = preparation.prepare(.audio, authority).?;
    try std.testing.expectEqual(@as(u64, 5), fetch.credential_generation);
    try std.testing.expectEqualStrings(models_contract.metask_audio_generations_url, fetch.input.endpoint);
    var token: [32]u8 = undefined;
    const len = fetch.input.credential.read_fn(fetch.input.credential.context, &token).?;
    try std.testing.expectEqualStrings("access-now", token[0..len]);
    _ = try fetch.input.transport.perform(query, &going, &.{});
    try std.testing.expectEqualStrings("get " ++ models_contract.metask_videos_url, fixture.sent[0..fixture.sent_len]);
    fetch.deinit();
    fixture.signed_in = false;
    try std.testing.expect(preparation.prepare(.video, authority) == null);
}

test "a probe outcome reaches Models with what the Provider answered" {
    try std.testing.expectEqual(models_contract.CustomModelTestResult.connected, testResult(.connected));
    const refused = testResult(.{ .failed = .{ .reason = .provider_rejected, .http_status = 429, .category = .rate_limited } });
    try std.testing.expectEqual(models_contract.CustomModelTestFailure.Reason.provider_rejected, refused.failed.reason);
    try std.testing.expectEqual(@as(?u16, 429), refused.failed.http_status);
    try std.testing.expectEqual(@as(?models_contract.CustomModelTestFailure.Category, .rate_limited), refused.failed.category);
    const unreachable_provider = testResult(.{ .failed = .{ .reason = .run_failed, .transport = .tls } });
    try std.testing.expectEqual(@as(?models_contract.CustomModelTestFailure.Transport, .tls), unreachable_provider.failed.transport);
    try std.testing.expectEqual(models_contract.CustomModelTestFailure.Reason.cancelled, testResult(.{ .failed = .{ .reason = .cancelled } }).failed.reason);
}
