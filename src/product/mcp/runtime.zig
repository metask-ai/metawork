//! Live Product MCP aggregate for product state, refresh, apply, and test lifecycle.
//! Concrete executor, Agent Runtime, timer resources, publication, and complete
//! snapshot ownership remain outside and enter only through narrow capabilities.

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("metawork_agent_contract");
const configuration = @import("product_mcp_configuration");
const state_module = @import("product_mcp_state");
const policy = @import("product_mcp_policy");
const ports_module = @import("product_mcp_ports");
const log = @import("metawork_log_contract");
const RefreshLog = @import("refresh_log.zig");
const RefreshCause = state_module.RefreshCause;
const ConnectionLoss = state_module.ConnectionLoss;
const refresh_job = @import("product_mcp_refresh_job");
const view = @import("product_mcp_view");
const manage = @import("manage.zig");

/// What MCP's own operations fail with, its writers' output buffer among
/// them.
pub const Error = agent.Error || std.mem.Allocator.Error || std.Io.Writer.Error || error{
    ExecutorShuttingDown,
    QueueFull,
    CatalogLoading,
    CatalogUnavailable,
    McpManagementUnavailable,
    /// A management mutation met a running catalog refresh.
    McpManagementBusy,
    McpOauthScopeCapacity,
    RecoveryUnavailable,
    CatalogRequestGenerationExhausted,
};

pub const Capabilities = struct {
    management: bool,
    host: state_module.McpHostCapabilities,
    secret_max_bytes: usize = 0,
};
pub const NewTaskAdmission = struct {
    available: bool,
    selection: ?*const agent.McpSelection,
};
pub const ViewError = view.Error;
pub const TextProjection = view.TextProjection;
pub const McpHostCapabilities = state_module.McpHostCapabilities;
pub const McpStartupConfiguration = state_module.McpStartupConfiguration;
pub const McpAdmissionBlockReason = state_module.McpAdmissionBlockReason;
pub const McpAdmissionReady = state_module.McpAdmissionReady;
pub const McpAdmissionAuthority = state_module.McpAdmissionAuthority;
pub const RecoveryMcpAuthority = state_module.RecoveryMcpAuthority;
pub const emptyMembershipDigest = state_module.emptyMcpMembershipDigest;
pub const McpOauthRefreshBinding = state_module.McpOauthRefreshBinding;
pub const McpOauthRefreshBeginOutcome = state_module.McpOauthRefreshBeginOutcome;
pub const McpOauthAuthorizationPlan = state_module.McpOauthAuthorizationPlan;
pub const McpOauthAuthorizationBinding = state_module.McpOauthAuthorizationBinding;
pub const McpOauthAuthorizationOutcome = state_module.McpOauthAuthorizationOutcome;
pub const McpOauthOperationHandle = state_module.McpOauthOperationHandle;
pub const McpOauthCodeExchangeBinding = state_module.McpOauthCodeExchangeBinding;
pub const McpOauthOperationBeginOutcome = state_module.McpOauthOperationBeginOutcome;
pub const McpOauthCodeExchangeBeginOutcome = state_module.McpOauthCodeExchangeBeginOutcome;
pub const McpOauthExpiry = state_module.McpOauthExpiry;
pub const McpRuntimeAuthorizationFailure = state_module.McpRuntimeAuthorizationFailure;
pub const McpRuntimeAuthorizationFailureOutcome = state_module.McpRuntimeAuthorizationFailureOutcome;
pub const McpAuthorizationPhase = state_module.McpAuthorizationPhase;
pub const McpAuthorizationFailure = state_module.McpAuthorizationFailure;
pub const McpConnectionTestResult = state_module.McpConnectionTestResult;
pub const McpConfigurationApplyState = state_module.McpConfigurationApplyState;
pub const McpAuthorizationOperationView = state_module.McpAuthorizationOperationView;
pub const McpAuthorizationStart = state_module.McpAuthorizationStart;
pub const McpSecretCaptureTarget = state_module.McpSecretCaptureTarget;
pub const McpOauthRuntimeCommit = state_module.McpOauthRuntimeCommit;
pub const McpRefreshTimer = state_module.McpRefreshTimer;

/// Test-only access to the aggregate's internal kernel types and fixture
/// constructor. The production Product root publishes an empty struct here.
pub const testing = if (builtin.is_test) struct {
    pub const State = state_module.McpProductState;
    pub const RefreshJob = refresh_job.Job;

    pub fn init(
        allocator: std.mem.Allocator,
        ports: ports_module.Ports,
        initial_state: State,
    ) Runtime {
        return Runtime.init(allocator, ports, initial_state);
    }

    pub fn state(runtime: *Runtime) *State {
        return &runtime.state;
    }

    pub fn refreshJob(runtime: *Runtime) ?*RefreshJob {
        return runtime.refresh_job;
    }

    pub fn installRefreshJob(runtime: *Runtime, job: *RefreshJob) void {
        std.debug.assert(runtime.refresh_job == null);
        runtime.refresh_job = job;
    }
} else struct {};

/// Fallible startup preparation happens before the composition aggregate is
/// installed. `takeRuntime` is the final no-fail ownership move.
pub const Startup = struct {
    allocator: std.mem.Allocator,
    preparation: *configuration.Preparation,
    activation: ?*agent.McpActivation,
    activation_failed: bool,
    management: ?configuration.ManagementPort,
    host_capabilities: McpHostCapabilities,

    pub fn prepare(
        allocator: std.mem.Allocator,
        input: McpStartupConfiguration,
    ) Error!?Startup {
        const preparation = input.preparation orelse return null;
        const management = if (input.management) |management|
            try configuration.ManagementPort.init(
                allocator,
                if (preparation.registry) |registry| registry.value else null,
                management,
            )
        else
            null;
        return .{
            .allocator = allocator,
            .preparation = preparation,
            .activation = input.activation,
            .activation_failed = input.activation_failed,
            .management = management,
            .host_capabilities = input.host_capabilities,
        };
    }

    pub fn deinit(self: *Startup) void {
        if (self.management) |*management| management.deinit();
        self.* = undefined;
    }

    pub fn takeRuntime(self: *Startup, ports: ports_module.Ports) Runtime {
        const admission = state_module.initialMcpAdmission(
            self.activation,
            self.activation_failed,
            if (self.management) |*management| management else null,
        );
        const runtime = Runtime.init(
            self.allocator,
            ports,
            .{
                .preparation = self.preparation.take(),
                .activation = self.activation,
                .activation_failed = self.activation_failed,
                .management = self.management,
                .admission = admission,
                .host_capabilities = self.host_capabilities,
            },
        );
        self.management = null;
        self.* = undefined;
        return runtime;
    }
};

pub fn writeProjection(
    runtime: ?*const Runtime,
    writer: *std.Io.Writer,
    text: view.TextProjection,
) view.Error!void {
    return view.writeProjection(writer, .{
        .state = if (runtime) |value| &value.state else null,
        .refresh_job_active = if (runtime) |value| value.refresh_job != null else false,
        .text = text,
    });
}

/// The static slots an installation's card fills: a STDIO server's
/// environment variables or an HTTP server's headers.
fn installationSlots(server: configuration.ServerWire) []const configuration.SecretSlotWire {
    if (!std.mem.eql(u8, server.auth.kind, "static")) return &.{};
    return if (std.mem.eql(u8, server.transport.kind, "stdio")) server.transport.environment else server.transport.headers;
}

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    ports: ports_module.Ports,
    /// Aggregate-owned MCP state. Production composition consumes it only
    /// through Runtime typed operations; direct access is test-seam only.
    state: state_module.McpProductState,
    /// The ManageMcp ingress, and the directory main publishes to it.
    manage_mailbox: manage.Mailbox,
    installation_request: ?manage.AddPayload = null,
    /// A removal taken from the ingress, until main carries it out.
    removal_request: ?manage.RemovePayload = null,
    /// The last ManageMcp request from a Run that MetaWork did not carry
    /// out, shown under that Run.
    request_notice: ?RequestNotice = null,
    /// The published directory no longer matches the state.
    directory_stale: bool = true,
    refresh_job: ?*refresh_job.Job = null,
    refresh_pending_auto_retry: bool = false,
    refresh_pending_cooldown_retry: bool = false,
    refresh_job_auto_retry: bool = false,
    refresh_job_cooldown_retry: bool = false,
    deferred_retry_tasks: [16]u64 = @splat(0),
    deferred_retry_task_count: u8 = 0,
    deferred_retry_ready: bool = false,
    refresh_log: RefreshLog,
    runtime_auth_delivery_pending: bool = false,
    shutting_down: bool = false,
    changed: bool = false,

    fn init(
        allocator: std.mem.Allocator,
        ports: ports_module.Ports,
        initial_state: state_module.McpProductState,
    ) Runtime {
        var runtime: Runtime = .{
            .allocator = allocator,
            .ports = ports,
            .state = initial_state,
            .refresh_log = .{ .allocator = allocator, .since_ms = ports.timer.now() },
            .manage_mailbox = .{ .allocator = allocator, .notifier = ports.notifier },
        };
        runtime.observeOauthTime();
        return runtime;
    }

    fn observeOauthTime(self: *Runtime) void {
        if (self.state.management) |*management|
            management.oauth_schedule.observeTime(self.ports.unix_clock.nowMs());
    }

    fn installCommittedDesired(self: *Runtime, admission: McpAdmissionAuthority) void {
        self.observeOauthTime();
        policy.installCommittedDesiredState(&self.state, &self.state.management.?, admission);
        self.pruneConnectionLosses();
        self.finishConvergence();
    }

    pub fn deinit(self: *Runtime) void {
        if (self.installation_request) |*value| value.deinit();
        if (self.removal_request) |*value| value.deinit();
        self.manage_mailbox.deinit();
        std.debug.assert(self.refresh_job == null);
        self.ports.timer.cancel();
        if (!self.shutting_down) self.reportRefreshStats(true);
        self.refresh_log.deinit();
        self.state.deinit();
        self.* = undefined;
    }

    pub fn hasRefreshJob(self: *const Runtime) bool {
        return self.refresh_job != null;
    }

    /// Capture availability together with the synchronous Selection borrow,
    /// rather than sampling readiness again after copying that pointer.
    pub fn selectionForNewTask(self: *Runtime) NewTaskAdmission {
        self.expireAdmission();
        if (self.shutting_down or !self.state.committed or self.state.admission != .ready or self.admissionExpired())
            return .{ .available = false, .selection = null };
        const selection = policy.selectionForNewTask(&self.state);
        if (selection == null and self.state.admission.ready.selection != null)
            return .{ .available = false, .selection = null };
        return .{ .available = true, .selection = selection };
    }

    pub fn newTaskAuthorityReady(self: *const Runtime) bool {
        return !self.shutting_down and self.state.committed and self.state.admission == .ready and !self.admissionExpired();
    }

    pub fn authorizationOperation(
        self: *const Runtime,
    ) ?state_module.McpAuthorizationOperationView {
        return policy.authorizationOperation(&self.state);
    }

    pub fn serverOperationBusy(self: *const Runtime, server_id: []const u8) bool {
        return policy.serverOperationBusy(&self.state, server_id);
    }

    pub fn capabilities(self: *const Runtime) Capabilities {
        const management = self.state.committed and self.state.management != null;
        return .{
            .management = management,
            .host = if (management) self.state.host_capabilities else .{},
            .secret_max_bytes = if (management)
                self.state.management.?.limits.max_credential_secret_bytes
            else
                0,
        };
    }

    pub fn recoveryGeneration(self: *const Runtime) ?u64 {
        if (!self.authorityStable()) return null;
        return policy.recoveryGeneration(&self.state, self.refresh_job != null);
    }

    pub fn authorityStable(self: *const Runtime) bool {
        return self.state.admissionFresh() and !self.admissionExpired();
    }

    pub fn recoveryAuthority(self: *Runtime) Error!state_module.RecoveryMcpAuthority {
        if (!self.authorityStable()) return error.RecoveryUnavailable;
        const ready = switch (self.state.admission) {
            .ready => |value| value,
            .blocked => return error.RecoveryUnavailable,
        };
        const activation = self.state.activation orelse {
            if (ready.catalog_generation != null) return error.RecoveryUnavailable;
            return .{ .selection = null, .catalog_generation = null };
        };
        if (ready.catalog_generation == null or
            ready.catalog_generation.? != activation.catalogGeneration())
            return error.RecoveryUnavailable;
        const registry = if (self.state.management) |*management|
            management.desiredRegistry() orelse return error.RecoveryUnavailable
        else if (self.state.preparation.registry) |registry|
            registry.value
        else
            return error.RecoveryUnavailable;
        const health = activation.serverHealth();
        const allowlists = try self.allocator.alloc(agent.McpServerAllowlist, health.len);
        defer self.allocator.free(allowlists);
        for (health, allowlists) |server, *allowlist| {
            const desired = state_module.findMcpServer(registry.servers, server.id) orelse
                return error.RecoveryUnavailable;
            allowlist.* = .{
                .id = server.id,
                .tools = policy.serverToolsForAdmission(registry, desired),
            };
        }
        return .{
            .selection = self.ports.catalog.createAdmissionSelection(
                activation,
                allowlists,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.RecoveryUnavailable,
            },
            .catalog_generation = activation.catalogGeneration(),
        };
    }

    /// What a Task created now would receive, including none while MCP
    /// admission is unavailable: what an existing Task's Session takes when
    /// its next Run must replace the selection (see `taskPlan`). The
    /// selection is borrowed from the published admission.
    pub const TaskTarget = struct {
        available: bool,
        selection: ?*const agent.McpSelection,
        digest: [32]u8,
    };

    /// A selection whose server the applied registry cannot name gives no
    /// MCP tool, as an unavailable admission does; it never blocks a Task.
    pub fn taskTarget(self: *Runtime) std.mem.Allocator.Error!TaskTarget {
        const admission = self.selectionForNewTask();
        const servers: []const configuration.ServerWire = if (self.state.preparation.registry) |registry| registry.value.servers else &.{};
        const digest = state_module.mcpMembershipDigest(self.allocator, admission.selection, servers) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMcpSelection => return .{ .available = false, .selection = null, .digest = state_module.emptyMcpMembershipDigest() },
        };
        return .{ .available = admission.available, .selection = admission.selection, .digest = digest };
    }

    pub fn retainTaskReference(self: *Runtime, task_id: u64, selection: ?*const agent.McpSelection) Error!void {
        for (self.state.task_references.items) |reference| if (reference.task_id == task_id) return error.InvalidMcpSelection;
        const reference = try self.prepareTaskReference(task_id, selection) orelse return;
        self.state.task_references.appendAssumeCapacity(reference);
        self.referencesChanged();
    }

    /// What a Task's next Run does with its Session's MCP selection.
    pub const TaskPlan = struct {
        /// The membership the Session should hold for the Run. When it
        /// equals what the Session holds, the Run makes no call.
        digest: [32]u8,
        /// Whether replacing the selection with the target drops a tool the
        /// user no longer configures as the Session took it, or, while the
        /// registry cannot say what the user configures, any tool at all.
        removes: bool,
        /// Held tools the user still configures that the target lacks, as
        /// their server cannot be reached, its catalog expired or its OAuth
        /// grant is being renewed.
        carried: usize,
    };

    /// The Task's Session follows what the user configures, not what can be
    /// reached right now. A held tool the target lacks only because its
    /// server is unavailable stays carried: the Session keeps its selection
    /// and grants, and AgentCore leaves the tool out of each Run until the
    /// server is back. So the selection is replaced only when the user
    /// dropped something the Session holds or the target brings a tool the
    /// Session lacks; a replacement then takes the target and lets the
    /// carried tools go, since AgentCore refuses a selector it cannot
    /// resolve. While the registry cannot say what the user configures,
    /// nothing is carried and the Session takes the target, as a Task
    /// created now would. A Task with no reference holds no MCP tool.
    pub fn taskPlan(self: *const Runtime, task_id: u64, target: TaskTarget) std.mem.Allocator.Error!TaskPlan {
        const held: []const state_module.McpTaskReference.Tool = for (self.state.task_references.items) |*reference| {
            if (reference.task_id == task_id) break reference.tools;
        } else &.{};
        const applied: []const configuration.ServerWire = if (self.state.preparation.registry) |registry| registry.value.servers else &.{};
        const selected: []const agent.McpActivationTool = if (target.selection) |value| value.selectedTools() else &.{};
        const members = self.membershipRegistry();
        const tools = try self.allocator.alloc(state_module.McpTaskReference.Tool, selected.len + held.len);
        defer self.allocator.free(tools);
        for (selected, tools[0..selected.len]) |tool, *entry| {
            // `taskTarget` gives no selection whose server the applied
            // registry cannot name.
            const server = state_module.findMcpServer(applied, tool.server_id) orelse
                return .{ .digest = target.digest, .removes = held.len != 0, .carried = 0 };
            entry.* = .{ .server_id = tool.server_id, .name = tool.name, .fingerprint = configuration.runtimeDescriptorFingerprint(server) };
        }
        var count = selected.len;
        var removes = false;
        held: for (held) |tool| {
            for (tools[0..selected.len]) |taken| {
                if (!std.mem.eql(u8, taken.server_id, tool.server_id) or !std.mem.eql(u8, taken.name, tool.name)) continue;
                // A new source version is a new member.
                if (!std.mem.eql(u8, &taken.fingerprint, &tool.fingerprint)) removes = true;
                continue :held;
            }
            if (members) |registry| if (state_module.mcpMembershipKeeps(registry.servers, tool)) {
                tools[count] = tool;
                count += 1;
                continue :held;
            };
            removes = true;
        }
        const carried = count - selected.len;
        if (carried == 0) return .{ .digest = target.digest, .removes = removes, .carried = 0 };
        return .{ .digest = state_module.mcpMembershipDigestOf(tools[0..count]), .removes = removes, .carried = carried };
    }

    /// What the user configures, or null while the registry cannot say:
    /// MCP startup has not committed, or the desired registry is unread or
    /// its last write's outcome unknown. Without management the registry
    /// the Runtime started with is all the user configured.
    fn membershipRegistry(self: *const Runtime) ?configuration.RegistryWire {
        if (!self.state.committed) return null;
        if (self.state.management) |*management| {
            if (management.inspect().health != .ready) return null;
            return management.desiredRegistry();
        }
        return if (self.state.preparation.registry) |registry| registry.value else null;
    }

    /// Allocates everything `installTaskReference` needs, so that the
    /// install after a successful Session replacement cannot fail.
    pub fn prepareTaskReference(self: *Runtime, task_id: u64, selection: ?*const agent.McpSelection) Error!?state_module.McpTaskReference {
        const selected = selection orelse return null;
        if (selected.selectedTools().len == 0) return null;
        const registry = self.state.preparation.registry orelse return error.InvalidMcpSelection;
        try self.state.task_references.ensureUnusedCapacity(self.allocator, 1);
        return state_module.McpTaskReference.init(self.allocator, task_id, selected, registry.value.servers) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidMcpSelection => return error.InvalidMcpSelection,
        };
    }

    /// Takes `prepared`, the Task's new Session membership, in place of the
    /// previous one. A Run in progress keeps its claim.
    pub fn installTaskReference(self: *Runtime, task_id: u64, prepared: ?state_module.McpTaskReference) void {
        var in_flight = false;
        for (self.state.task_references.items, 0..) |reference, index| {
            if (reference.task_id != task_id) continue;
            in_flight = reference.in_flight;
            var removed = self.state.task_references.orderedRemove(index);
            removed.deinit();
            break;
        }
        if (prepared) |value| {
            var reference = value;
            reference.in_flight = in_flight;
            self.state.task_references.appendAssumeCapacity(reference);
        }
        self.referencesChanged();
    }

    pub fn releaseTaskReference(self: *Runtime, task_id: u64) void {
        self.removeDeferredRetryTask(task_id);
        for (self.state.task_references.items, 0..) |reference, index| {
            if (reference.task_id != task_id) continue;
            var removed = self.state.task_references.orderedRemove(index);
            removed.deinit();
            self.referencesChanged();
            return;
        }
    }

    pub fn deferRetryAfterTaskAdmission(self: *Runtime, task_id: u64) void {
        if (self.shutting_down or task_id == 0) return;
        const count: usize = self.deferred_retry_task_count;
        for (self.deferred_retry_tasks[0..count]) |existing| {
            if (existing == task_id) return;
        }
        if (count == self.deferred_retry_tasks.len) {
            std.mem.copyForwards(u64, self.deferred_retry_tasks[0 .. count - 1], self.deferred_retry_tasks[1..count]);
            self.deferred_retry_tasks[count - 1] = task_id;
            return;
        }
        self.deferred_retry_tasks[count] = task_id;
        self.deferred_retry_task_count += 1;
    }

    fn removeDeferredRetryTask(self: *Runtime, task_id: u64) void {
        const count: usize = self.deferred_retry_task_count;
        for (self.deferred_retry_tasks[0..count], 0..) |existing, index| {
            if (existing != task_id) continue;
            if (index + 1 < count) {
                std.mem.copyForwards(u64, self.deferred_retry_tasks[index .. count - 1], self.deferred_retry_tasks[index + 1 .. count]);
            }
            self.deferred_retry_task_count -= 1;
            self.deferred_retry_tasks[self.deferred_retry_task_count] = 0;
            return;
        }
    }

    fn noteTaskAdmissionForDeferredRetry(self: *Runtime, task_id: u64) void {
        const count: usize = self.deferred_retry_task_count;
        for (self.deferred_retry_tasks[0..count], 0..) |existing, index| {
            if (existing != task_id) continue;
            if (index + 1 < count) {
                std.mem.copyForwards(u64, self.deferred_retry_tasks[index .. count - 1], self.deferred_retry_tasks[index + 1 .. count]);
            }
            self.deferred_retry_task_count -= 1;
            self.deferred_retry_tasks[self.deferred_retry_task_count] = 0;
            self.deferred_retry_ready = true;
            return;
        }
    }

    pub fn flushDeferredRetry(self: *Runtime) bool {
        if (self.shutting_down or !self.deferred_retry_ready) return false;
        self.deferred_retry_ready = false;
        return self.retryExhaustedConnections();
    }

    /// Claims the Task's members for the Run about to start, before the
    /// next lifecycle sync observes it.
    pub fn markTaskRunStarting(self: *Runtime, task_id: u64) void {
        self.noteTaskAdmissionForDeferredRetry(task_id);
        for (self.state.task_references.items) |*reference| {
            if (reference.task_id != task_id or reference.in_flight) continue;
            self.claimTaskRun(reference);
            self.referencesChanged();
            return;
        }
    }

    /// The Run starting holds what its Task's Session holds, except a member
    /// the Session only carries and that cannot be loaded now: AgentCore
    /// leaves its tools out of the Run, so holding it would only keep it
    /// loaded for nothing. A member that stops being loadable once the Run
    /// has started stays held until the Run ends.
    fn claimTaskRun(self: *const Runtime, reference: *state_module.McpTaskReference) void {
        reference.in_flight = true;
        const management = if (self.state.management) |*value| value else null;
        const members = if (management != null) self.membershipRegistry() else null;
        for (reference.tools) |*tool| {
            const registry = members orelse {
                tool.unloadable_at_run_start = false;
                continue;
            };
            tool.unloadable_at_run_start = state_module.mcpMembershipKeeps(registry.servers, tool.*) and
                !configuration.runtimeLoadEligible(state_module.findMcpServer(registry.servers, tool.server_id).?, management.?.limits);
        }
    }

    pub const TaskRunProbe = struct {
        context: *const anyopaque,
        running_fn: *const fn (*const anyopaque, u64) bool,
    };

    /// Aligns each reference with whether its Task has a Run in progress. A
    /// member that only an ended Run kept is released by the next convergence.
    pub fn syncTaskRuns(self: *Runtime, probe: TaskRunProbe) bool {
        var changed = false;
        for (self.state.task_references.items) |*reference| {
            const running = probe.running_fn(probe.context, reference.task_id);
            if (reference.in_flight == running) continue;
            if (running) self.claimTaskRun(reference) else reference.in_flight = false;
            changed = true;
        }
        if (changed) self.referencesChanged();
        return changed;
    }

    fn referencesChanged(self: *Runtime) void {
        self.updateMemberReferenceCounts();
        self.markChanged();
        if (!self.shutting_down) if (self.state.management) |*management| if (management.runtime_manifest) |*manifest| {
            if (manifest.nextStep(management.desiredRegistry(), management.limits, &management.convergence) != null)
                _ = self.ports.notifier.notify();
        };
    }

    /// Only a Run in progress keeps a member the Desired registry no longer
    /// admits. An eligible member is loaded whatever these counts say.
    fn updateMemberReferenceCounts(self: *Runtime) void {
        const management = if (self.state.management) |*value| value else return;
        const manifest = if (management.runtime_manifest) |*value| value else return;
        for (manifest.entries) |*entry| {
            entry.task_references = 0;
            if (entry.state != .loaded) continue;
            for (self.state.task_references.items) |reference| {
                if (!reference.in_flight) continue;
                for (reference.tools) |tool| {
                    if (tool.unloadable_at_run_start) continue;
                    if (std.mem.eql(u8, tool.server_id, entry.id)) {
                        entry.task_references += 1;
                        break;
                    }
                }
            }
        }
    }

    pub fn inspectDesiredConfiguration(
        self: *const Runtime,
    ) ?configuration.ManagementInspection {
        const management = if (self.state.management) |*value| value else return null;
        var inspection = management.inspect();
        inspection.authorization_recovery_pending = policy.authorizationRecoveryPending(&self.state);
        return inspection;
    }

    pub fn writeDesiredConfiguration(
        self: *const Runtime,
        expected_generation: u64,
        output: []u8,
    ) Error![]const u8 {
        const management = if (self.state.management) |*value| value else return error.McpManagementUnavailable;
        const inspection = management.inspect();
        if (inspection.health != .ready or
            inspection.desired_generation != expected_generation)
            return error.McpManagementUnavailable;
        const registry = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        return configuration.encode(output, registry, management.limits) catch
            return error.McpManagementUnavailable;
    }

    pub fn writeConnectionApprovalDetails(
        self: *const Runtime,
        expected_generation: u64,
        server_id: []const u8,
        output: []u8,
    ) ![]const u8 {
        if (self.hasBlockingRefreshJob() or policy.serverMutationBusy(&self.state, server_id))
            return error.McpManagementUnavailable;
        const management = if (self.state.management) |*value| value else return error.McpManagementUnavailable;
        if (management.inspect().health != .ready or
            !policy.expectedGenerationMatches(management, expected_generation))
            return error.McpManagementUnavailable;
        const registry = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        const server = state_module.findMcpServer(registry.servers, server_id) orelse
            return error.McpManagementUnavailable;
        if (configuration.serverProblem(server, management.limits)) |problem|
            if (problem != .invalid_connection_approval)
                return error.McpManagementUnavailable;
        if (registry.oauth_operation) |operation|
            if (std.mem.eql(u8, operation.server_id, server_id))
                return error.McpManagementUnavailable;
        var writer = std.Io.Writer.fixed(output);
        try writeQuotedField(&writer, "Name", server.display_name);
        try writeQuotedField(&writer, "Protocol policy", server.negotiation);
        try writer.print("Timeout: {d} ms\n", .{server.timeout_ms});
        try writeQuotedField(&writer, "Authentication", server.auth.kind);
        if (!std.mem.eql(u8, server.transport.kind, "streamable_http")) {
            try writer.writeAll("Transport: STDIO\n");
            try writeQuotedField(&writer, "Executable", server.transport.command.?);
            try writer.writeAll("Arguments:\n");
            for (server.transport.arguments) |argument|
                try writeQuotedListItem(&writer, argument.literal.?);
            try writeQuotedField(
                &writer,
                "Working directory",
                server.transport.cwd orelse "(none)",
            );
            try writer.writeAll("Environment names:\n");
            for (server.transport.environment) |slot|
                try writeQuotedListItem(&writer, slot.name);
        } else {
            try writer.writeAll("Transport: Streamable HTTP\n");
            try writeQuotedField(&writer, "Endpoint", configuration.endpointDisplay(server.transport));
            try writer.writeAll("Header names:\n");
            for (server.transport.headers) |slot|
                try writeQuotedListItem(&writer, slot.name);
            if (server.auth.oauth) |oauth| {
                try writeQuotedField(&writer, "OAuth registration", oauth.registration.kind);
                if (oauth.registration.client_id) |client_id|
                    try writeQuotedField(&writer, "OAuth client ID", client_id);
            }
        }
        return writer.buffered();
    }

    pub fn validateSecretCapture(
        self: *const Runtime,
        expected_generation: u64,
        server_id: []const u8,
        target: state_module.McpSecretCaptureTarget,
    ) !void {
        if (self.hasBlockingRefreshJob() or policy.serverMutationBusy(&self.state, server_id))
            return error.McpManagementUnavailable;
        const management = if (self.state.management) |*value| value else return error.McpManagementUnavailable;
        if (management.inspect().health != .ready or
            !policy.expectedGenerationMatches(management, expected_generation))
            return error.McpManagementUnavailable;
        const registry = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        const server = state_module.findMcpServer(registry.servers, server_id) orelse
            return error.McpManagementUnavailable;
        if (server.connection_approval == null or
            configuration.serverProblem(server, management.limits) != null)
            return error.McpManagementUnavailable;
        switch (target) {
            .stdio_environment => |requested_name| {
                if (!std.mem.eql(u8, server.auth.kind, "static") or
                    !std.mem.eql(u8, server.transport.kind, "stdio"))
                    return error.McpManagementUnavailable;
                for (server.transport.environment) |slot| {
                    if (!std.ascii.eqlIgnoreCase(slot.name, requested_name)) continue;
                    return;
                }
                return error.McpManagementUnavailable;
            },
            .http_header => |requested_name| {
                if (!std.mem.eql(u8, server.auth.kind, "static") or
                    !std.mem.eql(u8, server.transport.kind, "streamable_http"))
                    return error.McpManagementUnavailable;
                for (server.transport.headers) |slot| {
                    if (!std.ascii.eqlIgnoreCase(slot.name, requested_name)) continue;
                    return;
                }
                return error.McpManagementUnavailable;
            },
            .installation_credential => |name| {
                // Only a value the installation still lacks, on its card.
                const operation = server.installation orelse return error.McpManagementUnavailable;
                if (operation.phase != .needs_credentials) return error.McpManagementUnavailable;
                for (installationSlots(server)) |slot| if (slot.credential_ref == null and std.ascii.eqlIgnoreCase(slot.name, name)) return;
                return error.McpManagementUnavailable;
            },
            .oauth_client_secret => {
                if (registry.oauth_operation != null) return error.McpManagementUnavailable;
                const oauth = server.auth.oauth orelse return error.McpManagementUnavailable;
                const method = oauth.registration.token_endpoint_auth_method orelse
                    return error.McpManagementUnavailable;
                if (!std.mem.eql(u8, oauth.registration.kind, "pre_registered") or
                    std.mem.eql(u8, method, "none") or oauth.registration.client_id == null)
                    return error.McpManagementUnavailable;
            },
        }
    }

    /// Returns and clears the product-state publication fact. The composition
    /// layer remains the sole owner of the global revision counter.
    pub fn takeChanged(self: *Runtime) bool {
        const changed = self.changed;
        self.changed = false;
        return changed;
    }

    fn markChanged(self: *Runtime) void {
        self.changed = true;
        self.directory_stale = true;
    }

    pub fn cancelRefreshTimer(self: *Runtime) void {
        self.ports.timer.cancel();
    }

    pub fn syncInitialHealth(self: *Runtime) bool {
        if (self.state.committed) return false;
        self.state.committed = true;
        return true;
    }

    pub fn requestRefresh(self: *Runtime, invalidate_admission: bool) Error!bool {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        self.state.refresh_failures = 0;
        self.state.refresh_paused = false;
        self.state.refresh_pause_reason = null;
        self.state.refresh_pause_cooldown_ended_ms = null;
        self.state.refresh_pause_cooldown_failures = 0;
        // A user refresh starts automatic reconnection and cooldown over.
        for (self.state.connection_losses.items) |*loss| {
            if (loss.exhausted) self.markChanged();
            loss.attempts = 0;
            loss.exhausted = false;
            loss.next_attempt_ms = null;
            loss.last_attempt_ended_ms = null;
            loss.cooldown_failures = 0;
        }
        if (self.refresh_job != null and self.refresh_job_auto_retry) {
            self.refresh_job_auto_retry = false;
            self.refresh_job_cooldown_retry = false;
            self.state.refresh_visible = true;
            if (invalidate_admission) policy.blockAdmission(&self.state, .refreshing);
            self.markChanged();
            _ = self.driveConnectionRecovery();
            return true;
        }
        if (self.refresh_job == null and self.state.refresh_pending != null and self.refresh_pending_auto_retry) {
            self.refresh_pending_auto_retry = false;
            self.refresh_pending_cooldown_retry = false;
            self.state.refresh_visible = true;
            if (invalidate_admission) policy.blockAdmission(&self.state, .refreshing);
            self.markChanged();
            _ = self.startPendingRefresh() catch self.armRefreshRetry();
            _ = self.driveConnectionRecovery();
            self.rearmRefreshTimer();
            return true;
        }
        const queued = try self.queueRefresh(.user, invalidate_admission, true);
        _ = self.driveConnectionRecovery();
        return queued;
    }

    /// AgentCore retired `server_id`'s connection: its tools fail until a
    /// catalog refresh opens a replacement. The member must still be loaded
    /// with the same source; anything else is a late report for a member the
    /// Runtime no longer holds. Admission is left as it is: blocking it would
    /// make each Task drop every MCP tool and its Session grants at its next
    /// Run, and a Run already admitted keeps its environment anyway.
    ///
    /// Until a refresh proves the member reconnected, further reports belong
    /// to the same loss and change nothing: a reconnection refresh whose own
    /// handshake fails reports too, and must not start its count over.
    pub fn observeConnectionLoss(self: *Runtime, server_id: []const u8, source: [32]u8) Error!bool {
        if (self.shutting_down) return false;
        if (!self.connectionRecoverable(server_id, &source)) return false;
        const reported_after = self.nextRefreshGeneration();
        const losses = &self.state.connection_losses;
        const existing = for (losses.items) |*loss| {
            if (std.mem.eql(u8, loss.server_id, server_id)) break loss;
        } else null;
        if (existing) |loss| {
            if (std.mem.eql(u8, &loss.source, &source)) return false;
            // Another source of the same id is another member's loss.
            loss.* = .{ .server_id = loss.server_id, .source = source, .reported_after = reported_after };
        } else {
            try losses.ensureUnusedCapacity(self.allocator, 1);
            const owned = try self.allocator.dupe(u8, server_id);
            losses.appendAssumeCapacity(.{ .server_id = owned, .source = source, .reported_after = reported_after });
        }
        if (self.ports.log_sink) |sink| sink.record(.warn, .@"mcp.connection_lost", .{
            .mcp_server_id = log.OpaqueId.mcpServer(server_id),
            .origin = log.Origin.external_service,
        });
        self.markChanged();
        _ = self.driveConnectionRecovery();
        return true;
    }

    /// Only a member the Runtime serves at `source`, and that the user has
    /// enabled at that same source, has a connection to recover. A disabled
    /// member kept for a Run in progress has none, and neither has one an
    /// edit or a removal is about to take away.
    fn connectionRecoverable(self: *const Runtime, server_id: []const u8, source: *const [32]u8) bool {
        const management = if (self.state.management) |*value| value else return false;
        const manifest = if (management.runtime_manifest) |*value| value else return false;
        const loaded = for (manifest.entries) |entry| {
            if (std.mem.eql(u8, entry.id, server_id))
                break entry.state == .loaded and std.mem.eql(u8, &entry.state.loaded, source);
        } else false;
        if (!loaded) return false;
        const desired = management.desiredRegistry() orelse return false;
        const server = state_module.findMcpServer(desired.servers, server_id) orelse return false;
        return server.enabled and std.mem.eql(u8, &configuration.runtimeDescriptorFingerprint(server), source);
    }

    /// The request generation the next refresh to open connections will
    /// carry: a queued one that has not started yet, or the one after.
    fn nextRefreshGeneration(self: *const Runtime) u64 {
        if (self.refresh_job == null and self.state.refresh_pending != null)
            return self.state.refresh_request_generation;
        return self.state.refresh_request_generation +| 1;
    }

    /// The refresh running, or else the one queued to start.
    fn comingRefreshGeneration(self: *const Runtime) ?u64 {
        if (self.refresh_job) |job| return job.request_generation;
        if (self.state.refresh_pending != null) return self.state.refresh_request_generation;
        return null;
    }

    /// Gives each loss due for an attempt a refresh that opens its
    /// connections after the loss: one already coming, or a new one. A
    /// running refresh that started before the loss cannot stand in for an
    /// attempt; its completion drives again. A paused catalog or an active
    /// OAuth authorization refreshes nothing, so the losses wait and carry on
    /// once it clears. A loss keeps its due time until a refresh carries its
    /// attempt, so when none can be queued the timer still comes back for
    /// it. Returns whether a refresh was queued.
    fn driveConnectionRecovery(self: *Runtime) bool {
        if (self.shutting_down or self.state.connection_losses.items.len == 0) return false;
        if (self.state.refresh_paused or self.hasActiveAuthorization()) return false;
        const now_ms = self.ports.timer.now();
        const coming = self.comingRefreshGeneration();
        var needs_refresh = false;
        for (self.state.connection_losses.items) |*loss| {
            if (loss.exhausted) continue;
            if (loss.recovery_generation) |generation| {
                if (coming == generation) continue;
                // Its refresh will not run: an apply or a pause dropped it,
                // or shutdown cancelled it. That is no attempt.
                loss.recovery_generation = null;
            }
            if (!attemptDue(loss, now_ms)) continue;
            if (coming) |generation| if (generation >= loss.reported_after) {
                beginAttempt(loss, generation);
                continue;
            };
            needs_refresh = true;
        }
        if (!needs_refresh or self.refresh_job != null) return false;
        // A refresh that fails to start may still be queued to start later.
        _ = self.queueRefresh(.connection_lost, false, false) catch {};
        const queued = self.comingRefreshGeneration() orelse {
            self.holdConnectionRecovery(now_ms);
            return false;
        };
        for (self.state.connection_losses.items) |*loss| {
            if (loss.exhausted or loss.recovery_generation != null or !attemptDue(loss, now_ms)) continue;
            if (queued >= loss.reported_after) beginAttempt(loss, queued);
        }
        return true;
    }

    fn attemptDue(loss: *const ConnectionLoss, now_ms: ?u64) bool {
        const due = loss.next_attempt_ms orelse return true;
        const now = now_ms orelse return false;
        return now >= due;
    }

    fn exhaustedRetryDue(loss: *const ConnectionLoss, now_ms: u64) bool {
        const ended_ms = loss.last_attempt_ended_ms orelse return false;
        return now_ms -| ended_ms >= ConnectionLoss.cooldownDelayMs(loss.cooldown_failures);
    }

    fn hasActiveAuthorization(self: *const Runtime) bool {
        if (self.state.authorization_operation != null) return true;
        const management = if (self.state.management) |*value| value else return false;
        const desired = management.desiredRegistry() orelse return false;
        return desired.oauth_operation != null;
    }

    fn hasBlockingRefreshJob(self: *const Runtime) bool {
        const job = self.refresh_job orelse return false;
        return !self.refresh_job_auto_retry or job.state.load(.acquire) != .queued;
    }

    fn clearRecoveryGeneration(self: *Runtime, generation: u64) void {
        for (self.state.connection_losses.items) |*loss| {
            if (loss.recovery_generation == generation) {
                loss.recovery_generation = null;
                if (loss.exhausted or self.state.refresh_paused) self.markChanged();
            }
        }
    }

    fn clearDroppedRecoveryGenerations(self: *Runtime) void {
        const coming = self.comingRefreshGeneration();
        for (self.state.connection_losses.items) |*loss| {
            if (loss.recovery_generation) |generation| if (coming != generation) {
                loss.recovery_generation = null;
                if (loss.exhausted or self.state.refresh_paused) self.markChanged();
            };
        }
    }

    /// Cancels a background auto-retry that has not yet been claimed by a
    /// worker. Does not count as an attempt, failure, or cooldown step.
    /// Returns false if a blocking or already-running refresh job remains.
    fn cancelQueuedAutoRetry(self: *Runtime) bool {
        if (self.refresh_job) |job| {
            if (!self.refresh_job_auto_retry) return false;
            if (!self.ports.executor.cancel(job)) return false;
            self.refresh_job = null;
            self.refresh_job_auto_retry = false;
            self.refresh_job_cooldown_retry = false;
            self.state.refresh_visible = false;
            self.clearRecoveryGeneration(job.request_generation);
            job.deinit();
            self.markChanged();
            self.rearmRefreshTimer();
            return true;
        }
        if (self.state.refresh_pending != null and self.refresh_pending_auto_retry) {
            const generation = self.state.refresh_request_generation;
            self.state.refresh_pending = null;
            self.refresh_pending_auto_retry = false;
            self.refresh_pending_cooldown_retry = false;
            self.state.refresh_visible = false;
            self.clearRecoveryGeneration(generation);
            self.markChanged();
            self.rearmRefreshTimer();
            return true;
        }
        return true;
    }

    /// Triggers one cooldown-gated reconnection refresh on user activity
    /// (foreground return or task/message entry) when either:
    /// - the catalog paused due to `consecutive_failures` and its cooldown elapsed, or
    /// - one or more enabled servers exhausted automatic reconnection and cooled down.
    /// Never runs while OAuth authorization is active, never touches
    /// `apply_outcome_unknown` pauses, and never invalidates current admission.
    pub fn retryExhaustedConnections(self: *Runtime) bool {
        if (self.shutting_down or self.state.runtime_uncertain) return false;
        if (self.hasActiveAuthorization()) return false;
        const management = if (self.state.management) |*value| value else return false;
        if (management.desiredRegistry() == null) return false;
        if (self.state.configuration_apply_state == .applying) return false;
        const now_ms = self.ports.timer.now() orelse return false;

        self.pruneConnectionLosses();

        if (self.state.refresh_paused) {
            if (self.state.refresh_pause_reason != .consecutive_failures) return false;
            const ended_ms = self.state.refresh_pause_cooldown_ended_ms orelse return false;
            if (now_ms -| ended_ms < ConnectionLoss.cooldownDelayMs(self.state.refresh_pause_cooldown_failures))
                return false;
            if (self.refresh_job != null or self.state.refresh_pending != null) return false;
            const started = self.queueCooldownRetryRefresh() catch return false;
            const queued = self.comingRefreshGeneration() orelse return started;
            for (self.state.connection_losses.items) |*loss| {
                if (loss.recovery_generation == null and queued >= loss.reported_after) {
                    loss.recovery_generation = queued;
                    self.markChanged();
                }
            }
            return true;
        }

        if (self.state.connection_losses.items.len == 0) return false;
        const coming = self.comingRefreshGeneration();
        var any_due = false;
        var attached = false;
        for (self.state.connection_losses.items) |*loss| {
            if (!loss.exhausted) continue;
            if (loss.recovery_generation) |generation| {
                if (coming == generation) continue;
                loss.recovery_generation = null;
                self.markChanged();
            }
            if (!exhaustedRetryDue(loss, now_ms)) continue;
            if (coming) |generation| if (generation >= loss.reported_after) {
                loss.recovery_generation = generation;
                self.markChanged();
                attached = true;
                continue;
            };
            any_due = true;
        }
        if (!any_due or self.refresh_job != null or self.state.refresh_pending != null) return attached;
        _ = self.queueCooldownRetryRefresh() catch return attached;
        const queued = self.comingRefreshGeneration() orelse return attached;
        for (self.state.connection_losses.items) |*loss| {
            if (!loss.exhausted or loss.recovery_generation != null) continue;
            if (queued >= loss.reported_after) {
                loss.recovery_generation = queued;
                self.markChanged();
                attached = true;
            }
        }
        return attached;
    }

    fn queueCooldownRetryRefresh(self: *Runtime) Error!bool {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        const mcp = &self.state;
        if (!mcp.committed) return error.CatalogUnavailable;
        switch (mcp.preparation.state) {
            .empty, .available => {},
            .unavailable => return error.CatalogUnavailable,
        }
        const management = if (mcp.management) |*value| value else return error.CatalogUnavailable;
        const inspection = management.inspect();
        if (inspection.health != .ready) return error.McpManagementUnavailable;
        _ = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        if (self.refresh_job != null or mcp.refresh_pending != null or self.catalogBoundaryBusy())
            return false;
        if (mcp.refresh_request_generation == std.math.maxInt(u64))
            return error.CatalogRequestGenerationExhausted;
        self.ports.timer.cancel();
        mcp.refresh_request_generation += 1;
        mcp.refresh_pending = if (mcp.refresh_failures > 0) .retry else .connection_lost;
        mcp.refresh_visible = true;
        self.refresh_pending_auto_retry = true;
        self.refresh_pending_cooldown_retry = true;
        const started = self.startPendingRefresh() catch |err| {
            self.armRefreshRetry();
            return err;
        };
        if (!started) self.refresh_log.counts.deferred +|= 1;
        self.markChanged();
        self.rearmRefreshTimer();
        return started;
    }

    /// `generation` carries the loss's next attempt; its end settles it.
    fn beginAttempt(loss: *ConnectionLoss, generation: u64) void {
        loss.recovery_generation = generation;
        loss.next_attempt_ms = null;
    }

    /// No refresh could be queued for the attempts due now, so they keep
    /// their due times and the timer comes back for them, no sooner than a
    /// second from now: what kept the refresh out rarely clears at once.
    fn holdConnectionRecovery(self: *Runtime, now_ms: ?u64) void {
        if (now_ms) |now|
            self.state.refresh_not_before_ms = @max(self.state.refresh_not_before_ms orelse 0, now +| 1_000);
        self.rearmRefreshTimer();
    }

    /// Settles what a completed refresh shows. Any refresh that opened its
    /// connections after a loss and finds the server ready ends the loss,
    /// whatever started the refresh and whatever the loss was doing. Only
    /// the end of the loss's own attempt without the server ready counts:
    /// the next attempt waits, and after the last one automatic reconnection
    /// stops. A refresh the catalog made for its own reasons costs nothing.
    fn settleConnectionLosses(self: *Runtime, generation: u64, activation: ?*const agent.McpActivation, is_cooldown_retry: bool) void {
        const now_ms = self.ports.timer.now();
        const losses = &self.state.connection_losses;
        var index: usize = 0;
        while (index < losses.items.len) {
            const loss = &losses.items[index];
            // Ready as the MCP page shows it: connected, with a fresh catalog.
            const ready = generation >= loss.reported_after and
                if (activation) |current| state_module.serverReady(current, loss.server_id) else false;
            if (ready) {
                if (self.ports.log_sink) |sink| sink.record(.info, .@"mcp.connection_restored", .{
                    .mcp_server_id = log.OpaqueId.mcpServer(loss.server_id),
                    .attempts = loss.attempts,
                });
                self.allocator.free(loss.server_id);
                _ = losses.orderedRemove(index);
                self.markChanged();
                continue;
            }
            if (loss.exhausted) {
                if (loss.recovery_generation == generation) {
                    loss.recovery_generation = null;
                    self.markChanged();
                }
                if (generation >= loss.reported_after) {
                    if (now_ms) |now| loss.last_attempt_ended_ms = now;
                    if (is_cooldown_retry) {
                        loss.cooldown_failures = @min(
                            loss.cooldown_failures +| 1,
                            @as(u8, @intCast(ConnectionLoss.cooldown_delays_ms.len - 1)),
                        );
                    }
                }
            } else if (loss.recovery_generation == generation) {
                loss.recovery_generation = null;
                loss.last_attempt_ended_ms = now_ms;
                loss.attempts +|= 1;
                if (loss.attempts >= ConnectionLoss.max_attempts or now_ms == null) {
                    self.exhaustConnectionLoss(loss);
                } else {
                    loss.next_attempt_ms = now_ms.? +| ConnectionLoss.retry_delays_ms[loss.attempts - 1];
                }
            }
            index += 1;
        }
    }

    fn exhaustConnectionLoss(self: *Runtime, loss: *ConnectionLoss) void {
        loss.exhausted = true;
        loss.next_attempt_ms = null;
        loss.recovery_generation = null;
        if (self.ports.log_sink) |sink| sink.record(.warn, .@"mcp.connection_recovery_stopped", .{
            .mcp_server_id = log.OpaqueId.mcpServer(loss.server_id),
            .attempts = loss.attempts,
        });
        self.markChanged();
    }

    /// Drops the losses of members with no connection left to recover: no
    /// longer held, held at another source, disabled, edited or removed.
    fn pruneConnectionLosses(self: *Runtime) void {
        const losses = &self.state.connection_losses;
        var index: usize = 0;
        while (index < losses.items.len) {
            const loss = losses.items[index];
            if (self.connectionRecoverable(loss.server_id, &loss.source)) {
                index += 1;
                continue;
            }
            self.allocator.free(loss.server_id);
            _ = losses.orderedRemove(index);
            self.markChanged();
        }
    }

    fn nextConnectionRecoveryMs(self: *const Runtime) ?u64 {
        if (self.state.refresh_paused) return null;
        var earliest: ?u64 = null;
        for (self.state.connection_losses.items) |loss| {
            if (loss.exhausted) continue;
            const due = loss.next_attempt_ms orelse continue;
            earliest = @min(earliest orelse due, due);
        }
        return earliest;
    }

    fn queueRefresh(self: *Runtime, cause: RefreshCause, invalidate_admission: bool, visible: bool) Error!bool {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        const mcp = &self.state;
        if (!mcp.committed) return error.CatalogUnavailable;
        switch (mcp.preparation.state) {
            .empty, .available => {},
            .unavailable => return error.CatalogUnavailable,
        }
        const management = if (mcp.management) |*value| value else return error.CatalogUnavailable;
        const inspection = management.inspect();
        if (inspection.health != .ready) return error.McpManagementUnavailable;
        _ = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        mcp.refresh_visible = mcp.refresh_visible or visible;
        if (invalidate_admission) policy.blockAdmission(mcp, .refreshing);
        if (self.refresh_job != null or mcp.refresh_pending != null) {
            if (mcp.refresh_pending != null) {
                self.refresh_pending_auto_retry = false;
                self.refresh_pending_cooldown_retry = false;
            }
            self.refresh_log.counts.coalesced +|= 1;
            self.rearmRefreshTimer();
            return false;
        }
        if (mcp.refresh_request_generation == std.math.maxInt(u64))
            return error.CatalogRequestGenerationExhausted;
        self.ports.timer.cancel();
        mcp.refresh_request_generation += 1;
        mcp.refresh_pending = if (mcp.refresh_failures > 0) .retry else cause;
        self.refresh_pending_auto_retry = false;
        self.refresh_pending_cooldown_retry = false;
        const started = self.startPendingRefresh() catch |err| {
            self.armRefreshRetry();
            return err;
        };
        if (!started) self.refresh_log.counts.deferred +|= 1;
        self.rearmRefreshTimer();
        return started;
    }

    fn catalogBoundaryBusy(self: *const Runtime) bool {
        if (self.refresh_job != null or self.state.configuration_apply_state == .applying) return true;
        const management = if (self.state.management) |*value| value else return false;
        const registry = management.desiredRegistry() orelse return false;
        return registry.oauth_operation != null;
    }

    fn startPendingRefresh(self: *Runtime) Error!bool {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        const mcp = &self.state;
        if (mcp.runtime_uncertain) return error.CatalogUnavailable;
        const cause = mcp.refresh_pending orelse return false;
        if (self.catalogBoundaryBusy()) return false;
        const management = if (mcp.management) |*value| value else return error.CatalogUnavailable;
        const inspection = management.inspect();
        if (inspection.health != .ready) return error.McpManagementUnavailable;
        const desired = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        if (self.ports.timer.now()) |now_ms| if (mcp.refresh_not_before_ms) |not_before|
            if (now_ms < not_before) return false;
        const generation = mcp.refresh_request_generation;
        std.debug.assert(generation != 0);
        var refresh_arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer refresh_arena.deinit();
        const allowlists = try policy.buildRefreshAllowlists(
            refresh_arena.allocator(),
            mcp,
            desired,
        );
        const job = try self.allocator.create(refresh_job.Job);
        errdefer self.allocator.destroy(job);
        job.* = .{
            .allocator = self.allocator,
            .catalog = self.ports.catalog,
            .notifier = self.ports.notifier,
            .request_generation = generation,
            .arena = refresh_arena,
            .allowlists = allowlists,
            .build_admission = !self.state.runtime_uncertain,
        };
        try self.ports.executor.enqueue(job.executorJob());
        mcp.refresh_pending = null;
        self.refresh_job = job;
        self.refresh_job_auto_retry = self.refresh_pending_auto_retry;
        self.refresh_job_cooldown_retry = self.refresh_pending_cooldown_retry;
        self.refresh_pending_auto_retry = false;
        self.refresh_pending_cooldown_retry = false;
        self.refresh_log.counts.starts.getPtr(cause).* +|= 1;
        return true;
    }

    pub fn onRefreshTimer(self: *Runtime) bool {
        if (self.shutting_down) return false;
        self.expireAdmission();
        if (self.refresh_job != null) {
            self.rearmRefreshTimer();
            return true;
        }
        if (self.state.refresh_pending != null) {
            _ = self.startPendingRefresh() catch self.armRefreshRetry();
            self.rearmRefreshTimer();
            return true;
        }
        if (self.state.refresh_paused) return true;
        if (self.driveConnectionRecovery()) {
            self.rearmRefreshTimer();
            return true;
        }
        if (self.state.refresh_deadline_ms) |deadline| if (self.ports.timer.now()) |now_ms|
            if (now_ms < deadline) {
                self.rearmRefreshTimer();
                return true;
            };
        _ = self.queueRefresh(.ttl_expired, false, false) catch {
            if (self.refresh_job == null and self.state.refresh_pending == null)
                policy.blockAdmissionForCurrentState(&self.state);
        };
        return true;
    }

    const ActivationUpdate = union(enum) {
        refresh: *agent.McpActivation,
        failed: log.Origin,
        apply: ?*agent.McpActivation,
        clear,
    };

    fn replaceActivation(self: *Runtime, update: ActivationUpdate) void {
        const old = self.state.activation;
        const next: ?*agent.McpActivation = switch (update) {
            .refresh => |activation| activation,
            .apply => |activation| activation,
            .failed, .clear => null,
        };
        if (self.ports.log_sink) |sink| {
            if (update == .failed) {
                if (old) |previous| self.refresh_log.activationFailed(sink, previous, update.failed);
            } else {
                if (next) |current| self.refresh_log.compare(sink, old, current, if (update == .apply) .apply else .refresh);
                self.refresh_log.clearFailedServers();
            }
        }
        if (old) |previous| previous.deinit();
        self.state.activation = next;
    }

    fn reportRefreshStats(self: *Runtime, shutdown: bool) void {
        self.refresh_log.report(self.ports.log_sink, self.ports.timer.now(), &self.state, shutdown);
    }

    pub fn syncRefreshJob(self: *Runtime) bool {
        const job = self.refresh_job orelse return false;
        const job_state = job.state.load(.acquire);
        if (job_state == .queued or job_state == .running) return false;
        const is_cooldown_retry = self.refresh_job_cooldown_retry;
        self.refresh_job = null;
        self.refresh_job_auto_retry = false;
        self.refresh_job_cooldown_retry = false;
        const still_current = !self.shutting_down and
            self.state.refresh_request_generation == job.request_generation;
        const refreshed = job_state == .completed and job.outcome == .activated;
        switch (job_state) {
            .completed => switch (job.outcome) {
                .activated => |activated| {
                    if (still_current) {
                        self.replaceActivation(.{ .refresh = activated.activation });
                        self.state.activation_failed = false;
                        if (job.build_admission) {
                            policy.replaceAdmission(&self.state, .{ .ready = .{
                                .selection = activated.selection,
                                .catalog_generation = activated.activation.catalogGeneration(),
                            } });
                        } else {
                            policy.blockAdmissionForCurrentState(&self.state);
                        }
                        job.outcome = .empty;
                        self.state.refresh_visible = false;
                        self.state.refresh_schedule_failed = false;
                        self.updateRefreshDeadline();
                        if (activated.activation.state() == .unavailable or (job.build_admission and !self.state.admissionFresh())) {
                            self.refresh_log.counts.failed +|= 1;
                            self.recordRefreshFailure(.unknown, is_cooldown_retry);
                        } else {
                            self.refresh_log.counts.succeeded +|= 1;
                            self.state.refresh_failures = 0;
                            self.state.refresh_paused = false;
                            self.state.refresh_pause_reason = null;
                            self.state.refresh_pause_cooldown_ended_ms = null;
                            self.state.refresh_pause_cooldown_failures = 0;
                        }
                    }
                },
                .empty => if (still_current) {
                    self.refresh_log.counts.succeeded +|= 1;
                    self.replaceActivation(.clear);
                    self.state.activation_failed = false;
                    self.state.refresh_deadline_ms = null;
                    self.state.expiry_deadline_ms = null;
                    self.state.refresh_failures = 0;
                    self.state.refresh_paused = false;
                    self.state.refresh_pause_reason = null;
                    self.state.refresh_pause_cooldown_ended_ms = null;
                    self.state.refresh_pause_cooldown_failures = 0;
                    self.state.refresh_visible = false;
                    self.state.refresh_schedule_failed = false;
                    if (job.build_admission)
                        policy.replaceAdmission(&self.state, .{ .ready = .{
                            .selection = null,
                            .catalog_generation = null,
                        } })
                    else
                        policy.blockAdmissionForCurrentState(&self.state);
                },
                .unavailable => |failure| if (still_current) {
                    const origin = RefreshLog.failureOrigin(failure);
                    self.refresh_log.counts.failed +|= 1;
                    self.replaceActivation(.{ .failed = origin });
                    self.state.activation_failed = true;
                    self.state.refresh_deadline_ms = null;
                    self.state.expiry_deadline_ms = null;
                    self.state.refresh_visible = false;
                    policy.blockAdmission(&self.state, .activation_unavailable);
                    self.recordRefreshFailure(origin, is_cooldown_retry);
                },
                .retained => if (still_current) {
                    // Only the typed pre-publication rejection proves Core
                    // kept its catalog. The original deadline still applies.
                    self.state.refresh_visible = false;
                    self.expireAdmission();
                    self.refresh_log.counts.retained +|= 1;
                    self.recordRefreshFailure(RefreshLog.failureOrigin(.{ .activation = .refresh_rejected }), is_cooldown_retry);
                },
            },
            .cancelled => {
                self.state.refresh_visible = false;
                self.clearRecoveryGeneration(job.request_generation);
            },
            .queued, .running => unreachable,
        }
        if (still_current) {
            if (job_state == .completed) self.reportRefreshStats(false);
            if (self.ports.timer.now()) |now_ms|
                self.state.refresh_not_before_ms = @max(self.state.refresh_not_before_ms orelse 0, now_ms +| 1_000);
            if (job_state == .completed)
                self.settleConnectionLosses(job.request_generation, if (refreshed) self.state.activation else null, is_cooldown_retry);
        }
        job.deinit();
        self.releaseBoundary();
        _ = self.driveConnectionRecovery();
        return true;
    }

    pub fn beginConnectionTest(self: *Runtime, server_id: []const u8) Error!bool {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        if (self.state.configuration_apply_state == .applying)
            return error.CatalogLoading;
        if (self.state.connection_test) |test_state|
            if (test_state.result == null) return error.CatalogLoading;
        const management = if (self.state.management) |*value| value else return error.McpManagementUnavailable;
        const registry = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        if (state_module.findMcpServer(registry.servers, server_id) == null)
            return error.McpManagementUnavailable;
        self.state.connection_test = state_module.McpConnectionTest.init(server_id) orelse
            return error.McpManagementUnavailable;
        return true;
    }

    pub fn completeConnectionTest(
        self: *Runtime,
        server_id: []const u8,
        result: state_module.McpConnectionTestResult,
    ) bool {
        const test_state = if (self.state.connection_test) |*value| value else return false;
        if (test_state.result != null or
            !std.mem.eql(u8, test_state.serverId(), server_id)) return false;
        test_state.result = result;
        return true;
    }

    /// Freeze one real membership change and reserve its completion record.
    /// The returned snapshot is the complete candidate Runtime, not Desired.
    pub fn prepareConfigurationStep(
        self: *Runtime,
        expected_generation: u64,
        intent: configuration.RuntimeApplyIntent,
    ) Error!?configuration.RuntimeApplyStep {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        if (self.state.runtime_uncertain) return error.McpManagementUnavailable;
        if (self.catalogBoundaryBusy() or self.state.authorization_operation != null)
            return error.CatalogLoading;
        const management = if (self.state.management) |*value| value else return error.McpManagementUnavailable;
        if (management.inspect().health != .ready) return error.McpManagementUnavailable;
        const desired = management.desiredRegistry() orelse return error.McpManagementUnavailable;
        if (desired.generation != expected_generation or desired.oauth_operation != null)
            return error.McpManagementUnavailable;
        switch (intent) {
            .automatic => {},
            .retry_all => {
                for (desired.servers) |server| self.requestRejectedGrantRefresh(server);
                management.convergence.retry();
            },
            .retry_server => |id| {
                const server = state_module.findMcpServer(desired.servers, id) orelse return error.McpManagementUnavailable;
                self.requestRejectedGrantRefresh(server);
                management.convergence.retryServer(id);
            },
        }
        if (self.state.refresh_pending != null and try self.startPendingRefresh()) return error.CatalogLoading;
        if (self.ports.timer.now()) |now_ms| {
            if (self.state.refresh_deadline_ms) |deadline| {
                if (!self.state.refresh_paused and now_ms >= deadline and now_ms >= (self.state.refresh_not_before_ms orelse 0)) {
                    if (try self.queueRefresh(.ttl_expired, false, false)) return error.CatalogLoading;
                }
            }
        }
        var members: std.ArrayList(configuration.ServerWire) = .empty;
        defer members.deinit(self.allocator);
        const manifest = if (management.runtime_manifest) |*value| value else return error.McpManagementUnavailable;
        for (manifest.entries) |entry| {
            if (entry.state != .loaded) continue;
            const saved = self.state.preparation.registry orelse return error.McpManagementUnavailable;
            const server = state_module.findMcpServer(saved.value.servers, entry.id) orelse return error.McpManagementUnavailable;
            if (!std.mem.eql(u8, &configuration.runtimeDescriptorFingerprint(server), &entry.state.loaded))
                return error.McpManagementUnavailable;
            try members.append(self.allocator, server);
        }
        const plan = manifest.nextStep(desired, management.limits, &management.convergence) orelse {
            self.finishConvergence();
            return null;
        };
        if (plan.next_round) std.debug.assert(management.convergence.nextRound());
        const selected = plan.target;
        const existing = for (members.items, 0..) |member, index| {
            if (std.mem.eql(u8, member.id, selected.id())) break index;
        } else null;
        switch (selected.kind) {
            .remove => {
                _ = members.orderedRemove(existing orelse return error.McpManagementUnavailable);
            },
            .replace => members.items[existing orelse return error.McpManagementUnavailable] = state_module.findMcpServer(desired.servers, selected.id()) orelse return error.McpManagementUnavailable,
            .add => try members.append(self.allocator, state_module.findMcpServer(desired.servers, selected.id()) orelse return error.McpManagementUnavailable),
        }
        try management.convergence.prepare(self.allocator, selected);
        if (selected.kind != .remove) {
            const server = state_module.findMcpServer(desired.servers, selected.id()) orelse return error.McpManagementUnavailable;
            if (server.auth.oauth) |oauth| if (oauth.grant) |grant| {
                const expired = if (grant.expires_at_unix_ms) |expiry| if (self.ports.unix_clock.nowMs()) |now_ms| now_ms >= expiry else false else false;
                if (expired or management.oauth_schedule.refreshRequested(server.id)) {
                    // A live nonrefreshable grant must not be retired by local
                    // time. Its replacement has no automatic recovery route:
                    // report failure so the user can retry or authorize again.
                    const outcome: configuration.RuntimeConvergence.Outcome = if (selected.kind == .replace and grant.refresh_token_ref == null) .failed else .waiting_auth;
                    management.convergence.reject(selected, outcome);
                    self.markChanged();
                    return self.prepareConfigurationStep(expected_generation, .automatic);
                }
            };
        }
        var step = configuration.RuntimeApplyStep.init(self.allocator, desired, members.items, selected, management.limits) catch |err| {
            // A rejected composition has no Core effect, but is still a processed
            // attempt. Keep R intact and let the next candidate make progress.
            management.convergence.reject(selected, if (members.items.len > management.limits.max_servers) .capacity else .failed);
            self.state.configuration_apply_state = .failed;
            self.markChanged();
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.prepareConfigurationStep(expected_generation, .automatic);
        };
        errdefer step.deinit();
        _ = try self.beginConfigurationApply(expected_generation);
        self.state.apply_target = selected;
        self.markChanged();
        return step;
    }

    fn requestRejectedGrantRefresh(self: *Runtime, server: configuration.ServerWire) void {
        if (!server.enabled) return;
        const oauth = server.auth.oauth orelse return;
        const grant = oauth.grant orelse return;
        if (grant.refresh_token_ref == null) return;
        const management = &self.state.management.?;
        const manifest = management.runtime_manifest orelse return;
        const target = manifest.targetFor(server.id, management.desiredRegistry(), management.limits) orelse configuration.RuntimeApplyTarget.init(server.id, server, .replace);
        if (management.convergence.httpAuthRejected(target)) management.oauth_schedule.requestRefresh(server.id);
    }

    fn finishConvergence(self: *Runtime) void {
        if (self.shutting_down or self.state.configuration_apply_state == .applying or self.state.runtime_uncertain) return;
        const management = if (self.state.management) |*value| value else return;
        if (management.inspect().health != .ready) return;
        const manifest = if (management.runtime_manifest) |*value| value else return;
        management.convergence.discardObsolete(manifest, management.desiredRegistry(), management.limits);
        const apply_state: McpConfigurationApplyState = if (manifest.failureCount(management.desiredRegistry(), management.limits, &management.convergence) != 0) .failed else .idle;
        if (self.state.configuration_apply_state != apply_state) {
            self.state.configuration_apply_state = apply_state;
            self.markChanged();
        }
        if (self.state.admission == .blocked and self.state.admission.blocked == .pending_restart) {
            if (manifest.nextStep(management.desiredRegistry(), management.limits, &management.convergence) != null) return;
            const desired = management.desiredRegistry() orelse return;
            const admission: McpAdmissionAuthority = self.admissionForTarget(desired) catch .{ .blocked = .activation_unavailable };
            policy.replaceAdmission(&self.state, admission);
            self.updateAdmissionDeadline();
            self.markChanged();
        }
    }

    pub fn beginConfigurationApply(
        self: *Runtime,
        expected_generation: u64,
    ) Error!bool {
        if (self.shutting_down) return error.ExecutorShuttingDown;
        if (self.state.configuration_apply_state == .applying or
            self.refresh_job != null or
            self.state.authorization_operation != null)
            return error.CatalogLoading;
        const management = if (self.state.management) |*value| value else return error.McpManagementUnavailable;
        const inspection = management.inspect();
        if (inspection.health != .ready or
            inspection.desired_generation != expected_generation)
            return error.McpManagementUnavailable;
        const registry = management.desiredRegistry() orelse
            return error.McpManagementUnavailable;
        if (registry.oauth_operation != null) return error.CatalogLoading;
        self.state.configuration_apply_state = .applying;
        return true;
    }

    pub fn completeConfigurationApply(
        self: *Runtime,
        expected_generation: u64,
        preparation: *configuration.Preparation,
        manifest: *configuration.RuntimeManifest,
        activation: ?*agent.McpActivation,
        selection: ?*agent.McpSelection,
        activation_failed: bool,
    ) bool {
        if (self.state.configuration_apply_state != .applying) return false;
        const management = if (self.state.management) |*value| value else return false;
        const inspection = management.inspect();
        if (inspection.health != .ready or
            inspection.desired_generation != expected_generation or
            preparation.generation() != expected_generation)
            return false;

        if (self.shutting_down) {
            // Core already took the configuration. Accept its Manifest below,
            // but do not recreate leases released by beginShutdown.
            if (selection) |value| value.deinit();
            if (activation) |value| value.deinit();
            self.replaceActivation(.clear);
            self.state.activation_failed = true;
        } else {
            self.replaceActivation(.{ .apply = activation });
            self.state.activation_failed = activation_failed;
        }
        self.state.preparation.deinit();
        self.state.preparation = preparation.take();
        management.installRuntimeManifest(manifest);
        self.pruneConnectionLosses();
        self.updateMemberReferenceCounts();
        if (self.state.apply_target) |target| management.convergence.applied(target);
        self.state.apply_target = null;
        self.state.configuration_apply_state = .idle;
        self.state.refresh_pending = null;
        self.refresh_pending_auto_retry = false;
        self.refresh_pending_cooldown_retry = false;
        self.clearDroppedRecoveryGenerations();
        self.state.refresh_failures = 0;
        self.state.refresh_paused = false;
        self.state.refresh_pause_reason = null;
        self.state.refresh_pause_cooldown_ended_ms = null;
        self.state.refresh_pause_cooldown_failures = 0;
        self.state.refresh_visible = false;
        if (self.shutting_down) {
            policy.blockAdmission(&self.state, .shutting_down);
        } else if (activation_failed) {
            if (selection) |value| value.deinit();
            policy.blockAdmission(&self.state, .activation_unavailable);
        } else {
            policy.replaceAdmission(&self.state, .{ .ready = .{
                .selection = selection,
                .catalog_generation = if (activation) |value|
                    value.catalogGeneration()
                else
                    null,
            } });
        }
        self.state.connection_test = null;
        self.updateRefreshDeadline();
        self.finishConvergence();
        if (activation_failed and !self.shutting_down)
            _ = self.queueRefresh(.after_apply, false, false) catch self.armRefreshRetry();
        if (self.ports.log_sink) |sink| sink.record(.info, .@"mcp.apply_finished", .{
            .outcome = .applied,
            .reason = if (activation_failed) @as(?enum { activation_unavailable }, .activation_unavailable) else null,
            .origin = if (activation_failed) @as(?log.Origin, .unknown) else null,
        });
        self.releaseBoundary();
        // An apply clears any queued refresh; a loss still waiting asks again.
        _ = self.driveConnectionRecovery();
        return true;
    }

    pub fn failConfigurationApply(self: *Runtime, expected_generation: u64, reason: configuration.RuntimeApplyFailure) bool {
        if (self.state.configuration_apply_state != .applying) return false;
        const management = if (self.state.management) |*value| value else return false;
        if (management.inspect().desired_generation != expected_generation) return false;
        const targeted = self.state.apply_target != null;
        if (self.state.apply_target) |target| {
            if (reason != .unknown) management.convergence.reject(target, if (reason == .rejected) .rejected else .failed);
        }
        self.state.apply_target = null;
        self.state.configuration_apply_state = .failed;
        if (self.shutting_down)
            policy.blockAdmission(&self.state, .shutting_down)
        else if (reason == .unknown) {
            self.state.runtime_uncertain = true;
            self.state.refresh_pending = null;
            self.refresh_pending_auto_retry = false;
            self.refresh_pending_cooldown_retry = false;
            self.clearDroppedRecoveryGenerations();
            self.pauseRefresh(.apply_outcome_unknown, .unknown);
            self.state.refresh_deadline_ms = null;
            self.state.expiry_deadline_ms = null;
            self.ports.timer.cancel();
            policy.blockAdmission(&self.state, .activation_unavailable);
        } else {
            self.expireAdmission();
        }
        if (self.ports.log_sink) |sink| sink.record(.@"error", .@"mcp.apply_finished", .{
            .outcome = switch (reason) {
                .preparation => @as(enum { failed, rejected, unknown }, .failed),
                .rejected => .rejected,
                .unknown => .unknown,
            },
            .reason = reason,
            .origin = switch (reason) {
                .preparation => log.Origin.internal,
                .rejected => .external_service,
                .unknown => .unknown,
            },
        });
        if (targeted) self.finishConvergence();
        self.releaseBoundary();
        return true;
    }

    /// A ManageMcp request from a Run that MetaWork did not carry out.
    pub const RequestNotice = struct {
        task_id: u64,
        run_id: u64,
        action: enum { add, remove },
    };

    pub fn manageInput(self: *Runtime, io: std.Io) ?agent.McpManageInput {
        if (self.shutting_down) return null;
        const management = if (self.state.management) |*value| value else return null;
        if (management.inspect().health != .ready) return null;
        return self.manage_mailbox.input(io);
    }
    pub fn takeInstallation(self: *Runtime, io: std.Io) bool {
        const incoming = self.manage_mailbox.take(io) orelse return false;
        std.debug.assert(self.installation_request == null);
        self.installation_request = incoming;
        self.dismissRequestNoticeFor(incoming.task_id, incoming.run_id);
        self.markChanged();
        return true;
    }
    /// The removal a Run asked for, held until `endRemoval`.
    pub fn pendingRemoval(self: *Runtime, io: std.Io) ?struct { task_id: u64, run_id: u64, server_id: []const u8 } {
        if (self.removal_request == null) self.removal_request = self.manage_mailbox.takeRemoval(io);
        const value = self.removal_request orelse return null;
        return .{ .task_id = value.task_id, .run_id = value.run_id, .server_id = value.server_id };
    }
    /// Ends the pending removal; one not carried out is shown under its Run.
    pub fn endRemoval(self: *Runtime, done: bool) void {
        var value = self.removal_request orelse return;
        if (done) self.dismissRequestNoticeFor(value.task_id, value.run_id) else self.request_notice = .{ .task_id = value.task_id, .run_id = value.run_id, .action = .remove };
        value.deinit();
        self.removal_request = null;
        self.markChanged();
    }
    pub fn pendingInstallation(self: *const Runtime) ?struct { id: u64, task_id: u64, run_id: u64, json: []const u8 } {
        const value = self.installation_request orelse return null;
        return .{ .id = value.id, .task_id = value.task_id, .run_id = value.run_id, .json = value.draft.bytes };
    }
    /// Ends the pending installation `id` the coordinator is done with.
    /// It was rejected unless the coordinator started it, or the desired
    /// registry holds a server it installed for its Task and Run; a server
    /// removed after it started was still installed. False when `id` is not
    /// pending.
    pub fn releaseInstallation(self: *Runtime, io: std.Io, id: u64, started: bool) bool {
        const pending = self.pendingInstallation() orelse return false;
        if (pending.id != id) return false;
        var exists = started;
        if (self.state.management) |*management| if (management.desiredRegistry()) |registry| for (registry.servers) |server| {
            if (server.installation) |operation| if (operation.task_id == pending.task_id and operation.run_id == pending.run_id) {
                exists = true;
                break;
            };
        };
        _ = self.dismissInstallation(io, id, !exists);
        return true;
    }

    pub fn dismissInstallation(self: *Runtime, io: std.Io, id: u64, rejected: bool) bool {
        const value = if (self.installation_request) |*value| value else return false;
        if (id == 0 or value.id != id) return false;
        if (rejected) self.request_notice = .{ .task_id = value.task_id, .run_id = value.run_id, .action = .add };
        value.deinit();
        self.installation_request = null;
        _ = self.manage_mailbox.release(io, id);
        self.markChanged();
        return true;
    }
    fn dismissRequestNoticeFor(self: *Runtime, task_id: u64, run_id: u64) void {
        const notice = self.request_notice orelse return;
        if (notice.task_id == task_id and notice.run_id == run_id) self.request_notice = null;
    }
    pub fn closeInstallation(self: *Runtime, io: std.Io) void {
        self.manage_mailbox.close(io);
        if (self.installation_request) |*value| value.deinit();
        self.installation_request = null;
        if (self.removal_request) |*value| value.deinit();
        self.removal_request = null;
        self.request_notice = null;
    }
    pub fn dismissInstallationNotice(self: *Runtime) bool {
        if (self.request_notice == null) return false;
        self.request_notice = null;
        self.markChanged();
        return true;
    }

    /// Republishes the directory ManageMcp callbacks answer from, when the
    /// state changed since it was last published.
    pub fn publishDirectory(self: *Runtime, io: std.Io, text: TextProjection) void {
        if (!self.directory_stale or self.shutting_down) return;
        var directory = self.buildDirectory(text) catch return;
        errdefer directory.deinit(self.allocator);
        self.manage_mailbox.publish(io, directory);
        self.directory_stale = false;
    }

    fn buildDirectory(self: *const Runtime, text: TextProjection) (std.mem.Allocator.Error || ViewError)!manage.Directory {
        const management = if (self.state.management) |*value| value else return error.SnapshotTooLarge;
        if (management.inspect().health != .ready) return error.SnapshotTooLarge;
        // No Desired registry yet is the normal empty one.
        const servers = if (management.desiredRegistry()) |registry| registry.servers else &.{};
        var directory: manage.Directory = .{};
        errdefer directory.deinit(self.allocator);
        const entries = try self.allocator.alloc(manage.Entry, servers.len);
        var built: usize = 0;
        errdefer {
            for (entries[0..built]) |entry| {
                self.allocator.free(entry.id);
                self.allocator.free(entry.name);
            }
            self.allocator.free(entries);
        }
        for (servers, entries) |server, *entry| {
            const id = try self.allocator.dupe(u8, server.id);
            errdefer self.allocator.free(id);
            entry.* = .{
                .id = id,
                .name = try self.allocator.dupe(u8, server.display_name),
                .transport = if (std.mem.eql(u8, server.transport.kind, "stdio")) .stdio else .http,
                .class = if (server.installation) |operation|
                    if (operation.phase.active()) .installing else switch (operation.phase) {
                        .failed, .cancelled, .no_tools => if (configuration.installationTakenOver(server)) .settled else .repairable,
                        else => .settled,
                    }
                else
                    .settled,
                .busy = policy.serverOperationBusy(&self.state, server.id),
            };
            built += 1;
        }
        const list = try self.allocator.alloc(u8, agent.mcp_manage.max_list_bytes);
        errdefer self.allocator.free(list);
        var writer = std.Io.Writer.fixed(list);
        try view.writeModelList(&writer, .{ .state = &self.state, .refresh_job_active = self.refresh_job != null, .text = text });
        const used = writer.buffered().len;
        directory.entries = entries;
        directory.list = self.allocator.realloc(list, used) catch list[0..used];
        return directory;
    }

    /// The connectors' names every page has (view.zig).
    pub fn writeConnectors(self: *const Runtime, writer: *std.Io.Writer, text: TextProjection) ViewError!void {
        return view.writeConnectors(writer, &self.state, text);
    }

    pub fn writeInstallation(self: *const Runtime, writer: *std.Io.Writer, text: TextProjection) ViewError!void {
        writer.writeAll("{\"operations\":[") catch return error.SnapshotTooLarge;
        var count: usize = 0;
        if (self.state.management) |*management| if (management.desiredRegistry()) |registry| for (registry.servers) |server| {
            const operation = server.installation orelse continue;
            // The server's own row shows it from here on.
            if (configuration.installationTakenOver(server)) continue;
            if (count != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
            count += 1;
            const phase: []const u8 = if (operation.stop_pending) "cancelling" else @tagName(operation.phase);
            writer.print("{{\"serverId\":\"{s}\",\"taskId\":\"{d}\",\"runId\":\"{d}\",\"revision\":\"{d}\",\"desiredGeneration\":\"{d}\",\"displayName\":", .{ server.id, operation.task_id, operation.run_id, operation.revision, registry.generation }) catch return error.SnapshotTooLarge;
            try text.write_json_fn(text.context, writer, server.display_name);
            writer.print(",\"phase\":\"{s}\",\"failure\":", .{phase}) catch return error.SnapshotTooLarge;
            if (operation.failure) |failure| writer.print("\"{s}\"", .{@tagName(failure)}) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
            // Only an installation that failed on authorization explains how.
            writer.writeAll(",\"authorizationFailure\":") catch return error.SnapshotTooLarge;
            if (operation.phase == .failed and
                (operation.failure orelse .invalid_request) == .authorization_failed)
                try view.writeAuthorizationFailure(writer, text, &self.state, server.id)
            else
                writer.writeAll("null") catch return error.SnapshotTooLarge;
            // What the server reaches or runs: an HTTP origin, or a STDIO
            // executable, both already public on the MCP page.
            writer.writeAll(",\"targetOrigin\":") catch return error.SnapshotTooLarge;
            if (std.mem.eql(u8, server.transport.kind, "stdio")) {
                writer.writeAll("null,\"command\":") catch return error.SnapshotTooLarge;
                if (server.transport.command) |command| try text.write_json_fn(text.context, writer, command) else writer.writeAll("null") catch return error.SnapshotTooLarge;
            } else {
                if (configuration.transportOrigin(server.transport, 4096)) |origin|
                    try text.write_json_fn(text.context, writer, origin)
                else
                    writer.writeAll("null") catch return error.SnapshotTooLarge;
                writer.writeAll(",\"command\":null") catch return error.SnapshotTooLarge;
            }
            writer.print(",\"canCancel\":{},\"missingCredentials\":[", .{operation.phase.active()}) catch return error.SnapshotTooLarge;
            var missing: usize = 0;
            if (operation.phase == .needs_credentials) for (installationSlots(server)) |slot| if (slot.credential_ref == null) {
                if (missing != 0) writer.writeByte(',') catch return error.SnapshotTooLarge;
                missing += 1;
                try text.write_json_fn(text.context, writer, slot.name);
            };
            writer.writeAll("]}") catch return error.SnapshotTooLarge;
        };
        writer.writeAll("],\"notice\":") catch return error.SnapshotTooLarge;
        if (self.request_notice) |notice| writer.print("{{\"taskId\":\"{d}\",\"runId\":\"{d}\",\"action\":\"{s}\"}}", .{ notice.task_id, notice.run_id, @tagName(notice.action) }) catch return error.SnapshotTooLarge else writer.writeAll("null") catch return error.SnapshotTooLarge;
        writer.writeByte('}') catch return error.SnapshotTooLarge;
    }

    pub fn observeProcess(self: *Runtime, observation: configuration.ProcessObservation) Error!bool {
        if (self.shutting_down or observation.attempt == 0) return false;
        var close_warning_changed = false;
        if (observation.fact == .close_timed_out and (self.state.close_warning_server_id == null or
            !std.mem.eql(u8, self.state.close_warning_server_id.?, observation.server_id) or
            !std.mem.eql(u8, &self.state.close_warning_source, &observation.source) or
            self.state.close_warning_attempt != observation.attempt))
        {
            const owned_id = try self.allocator.dupe(u8, observation.server_id);
            if (self.state.close_warning_server_id) |previous| self.allocator.free(previous);
            self.state.close_warning_server_id = owned_id;
            self.state.close_warning_source = observation.source;
            self.state.close_warning_attempt = observation.attempt;
            self.state.close_warning_serial +%= 1;
            close_warning_changed = true;
            self.markChanged();
        }
        const management = if (self.state.management) |*value| value else return close_warning_changed;
        const registry = management.desiredRegistry() orelse return close_warning_changed;
        const server = state_module.findMcpServer(registry.servers, observation.server_id) orelse return close_warning_changed;
        if (!server.enabled or !std.mem.eql(u8, server.transport.kind, "stdio") or !std.mem.eql(u8, &observation.source, &configuration.runtimeDescriptorFingerprint(server))) return close_warning_changed;
        var index: usize = 0;
        while (index < self.state.process_observations.items.len) {
            const old = self.state.process_observations.items[index];
            const current = state_module.findMcpServer(registry.servers, old.server_id);
            if (current == null or !std.mem.eql(u8, &old.source, &configuration.runtimeDescriptorFingerprint(current.?))) {
                self.allocator.free(old.server_id);
                _ = self.state.process_observations.swapRemove(index);
            } else index += 1;
        }
        for (self.state.process_observations.items) |*old| {
            if (!std.mem.eql(u8, old.server_id, observation.server_id)) continue;
            if (observation.attempt < old.attempt or (observation.attempt > old.attempt and observation.fact != .pending)) return close_warning_changed;
            if (old.attempt == observation.attempt and old.fact == observation.fact) return close_warning_changed;
            old.attempt = observation.attempt;
            old.fact = observation.fact;
            const origin: ?log.Origin = switch (observation.fact) {
                .pending, .spawned => null,
                .executable_missing, .access_denied, .invalid_executable => .environment,
                .spawn_failed, .host_resource_unavailable => .unknown,
                .stdio_closed => .external_service,
                // The platform records this once when the close actually
                // expires; observing it is only a UI state update.
                .close_timed_out => null,
            };
            if (origin) |failure_origin| if (self.ports.log_sink) |sink| sink.record(.@"error", .@"mcp.process_failed", .{
                .mcp_server_id = log.OpaqueId.mcpServer(observation.server_id),
                .fact = observation.fact,
                .origin = failure_origin,
            });
            self.markChanged();
            return true;
        }
        if (observation.fact != .pending or self.state.process_observations.items.len >= management.limits.max_servers) return close_warning_changed;
        const owned_id = try self.allocator.dupe(u8, observation.server_id);
        errdefer self.allocator.free(owned_id);
        var owned = observation;
        owned.server_id = owned_id;
        try self.state.process_observations.append(self.allocator, owned);
        self.markChanged();
        return true;
    }

    pub const InstallationAction = union(enum) {
        none,
        authorize_oauth,
        advance: configuration.InstallationPhase,
        fail: configuration.InstallationFailure,
        finish,
    };

    /// The Application borrows only the data needed to carry out installation effects.
    pub const InstallationObservation = struct {
        generation: u64,
        server_id: [configuration.created_identity_bytes]u8,
        task_id: u64,
        run_id: u64,
        revision: u64,
        phase: configuration.InstallationPhase,
        active_elapsed_ms: u32,
        stop_pending: bool,
        source_available: bool = false,
        can_replace: bool,
        connection_phase: configuration.InstallationPhase,
        action: InstallationAction,
    };

    pub fn observeInstallation(self: *const Runtime, id: ?[]const u8) ?InstallationObservation {
        const management = if (self.state.management) |*value| value else return null;
        const registry = management.desiredRegistry() orelse return null;
        for (registry.servers) |server| {
            const operation = server.installation orelse continue;
            if (id) |value| {
                if (!std.mem.eql(u8, value, server.id)) continue;
            } else if (!operation.phase.active() and !operation.stop_pending) continue;
            const connection_phase: configuration.InstallationPhase =
                if (std.mem.eql(u8, server.auth.kind, "oauth") and !configuration.serverRuntimeAuthorizationReady(server))
                    .needs_oauth
                else
                    .connecting;
            const missing = for (installationSlots(server)) |slot| {
                if (slot.credential_ref == null) break true;
            } else false;
            return .{
                .generation = registry.generation,
                .server_id = server.id[0..configuration.created_identity_bytes].*,
                .task_id = operation.task_id,
                .run_id = operation.run_id,
                .revision = operation.revision,
                .phase = operation.phase,
                .active_elapsed_ms = operation.active_elapsed_ms,
                .stop_pending = operation.stop_pending,
                .can_replace = operation.phase.active() and operation.phase != .connecting,
                .connection_phase = connection_phase,
                .action = switch (operation.phase) {
                    // The user types each missing value on the card.
                    .preparing => if (missing) .{ .advance = .needs_credentials } else .{ .advance = connection_phase },
                    .needs_credentials => if (missing) .none else .{ .advance = connection_phase },
                    .needs_oauth => if (connection_phase == .connecting) .{ .advance = .connecting } else .authorize_oauth,
                    .connecting => if (self.installationConnectionFailed(server.id)) .{ .fail = .connection_failed } else .finish,
                    else => .none,
                },
            };
        }
        return null;
    }

    /// What an add of `request` comes to now: a new server, a repair of the
    /// one failed server of its name, or a refusal. Main's check, made again
    /// when it takes the request; names compare byte for byte.
    pub fn installationTarget(self: *const Runtime, request: agent.mcp_manage.Add) union(enum) { new, repair: [configuration.created_identity_bytes]u8, refused: agent.mcp_manage.Refusal } {
        const management = if (self.state.management) |*value| value else return .{ .refused = .unavailable };
        const registry = management.desiredRegistry() orelse return .new;
        const transport: manage.Transport = switch (request.transport) {
            .http => .http,
            .stdio => .stdio,
        };
        var found: ?configuration.ServerWire = null;
        for (registry.servers) |server| {
            if (!std.mem.eql(u8, server.display_name, request.name)) continue;
            if (found != null) return .{ .refused = .ambiguous };
            found = server;
        }
        const server = found orelse return .new;
        const operation = server.installation orelse return .{ .refused = .exists };
        if (operation.phase.active()) return .{ .refused = .busy };
        // A server the user has since enabled with tools works: not repaired.
        if (configuration.installationTakenOver(server)) return .{ .refused = .exists };
        // Only an identity Product created can be repaired in place.
        if (server.id.len != configuration.created_identity_bytes) return .{ .refused = .exists };
        return switch (operation.phase) {
            .failed, .cancelled, .no_tools => if ((transport == .stdio) == std.mem.eql(u8, server.transport.kind, "stdio"))
                .{ .repair = server.id[0..configuration.created_identity_bytes].* }
            else
                .{ .refused = .exists },
            else => .{ .refused = .exists },
        };
    }

    /// The tool call that submitted the request already carries the user's
    /// authorization for this installation under the Task's approval mode.
    pub fn startPendingInstallation(self: *Runtime, id: u64, request: agent.mcp_manage.Add, existing: ?[]const u8) Error!configuration.CreateResult {
        const pending = self.pendingInstallation() orelse return .{ .outcome = .rejected };
        if (pending.id != id) return .{ .outcome = .rejected };
        var names: [agent.mcp_manage.max_entries][]const u8 = undefined;
        var prefixes: [agent.mcp_manage.max_entries]configuration.InstallationPrefixWire = undefined;
        var prefix_count: usize = 0;
        var secrets: [agent.mcp_manage.max_entries]configuration.InstallationSecret = undefined;
        var secret_count: usize = 0;
        var composed: [agent.mcp_manage.max_entries]?[]u8 = @splat(null);
        defer for (composed) |value| if (value) |bytes| {
            std.crypto.secureZero(u8, bytes);
            self.allocator.free(bytes);
        };
        const connection: configuration.InstallationConnection = switch (request.transport) {
            .stdio => |stdio| blk: {
                for (stdio.env, 0..) |entry, i| {
                    names[i] = entry.name;
                    if (entry.value) |value| {
                        secrets[secret_count] = .{ .name = entry.name, .value = value };
                        secret_count += 1;
                    }
                }
                break :blk .{ .stdio = .{
                    .display_name = request.name,
                    .command = stdio.command,
                    .arguments = stdio.args,
                    .auth_mode = if (stdio.env.len != 0) .static else .none,
                    .environment_names = names[0..stdio.env.len],
                } };
            },
            .http => |http| blk: {
                if (http.oauth) break :blk .{ .oauth = .{ .display_name = request.name, .url = http.url, .client = .dynamic_registration } };
                for (http.headers, 0..) |entry, i| {
                    names[i] = entry.name;
                    if (entry.prefix.len != 0) {
                        prefixes[prefix_count] = .{ .name = entry.name, .prefix = entry.prefix };
                        prefix_count += 1;
                    }
                    if (entry.value) |value| {
                        const framed = try std.mem.concat(self.allocator, u8, &.{ entry.prefix, std.mem.trim(u8, value, " \t") });
                        composed[i] = framed;
                        secrets[secret_count] = .{ .name = entry.name, .value = framed };
                        secret_count += 1;
                    }
                }
                break :blk .{ .http = .{
                    .display_name = request.name,
                    .url = http.url,
                    .auth_mode = if (http.headers.len != 0) .static else .none,
                    .header_names = names[0..http.headers.len],
                } };
            },
        };
        const management = if (self.state.management) |*value| value else return .{ .outcome = .rejected };
        const inspection = management.inspect();
        return self.startInstallation(inspection.desired_generation orelse 0, connection, .{
            .task_id = pending.task_id,
            .run_id = pending.run_id,
            .existing_server_id = existing,
            .header_prefixes = prefixes[0..prefix_count],
            .secrets = secrets[0..secret_count],
        });
    }

    pub fn startInstallation(self: *Runtime, expected_generation: u64, connection: configuration.InstallationConnection, input: configuration.InstallationStart) Error!configuration.CreateResult {
        const management = self.mutableManagement(expected_generation, input.existing_server_id) orelse return .{ .outcome = self.generationOutcome(expected_generation) };
        var preparation = try management.prepareInstallationStart(expected_generation, connection, input);
        const id: ?[configuration.created_identity_bytes]u8 = switch (preparation) {
            .prepared => |*mutation| blk: {
                const servers = mutation.target().servers;
                const identity = input.existing_server_id orelse servers[servers.len - 1].id;
                if (identity.len != configuration.created_identity_bytes) {
                    mutation.deinit();
                    return .{ .outcome = .rejected };
                }
                break :blk identity[0..configuration.created_identity_bytes].*;
            },
            else => null,
        };
        const outcome = try self.commitPreparedMutation(&preparation, .install);
        return .{ .outcome = outcome, .server_id = if (outcome == .saved or outcome == .saved_recovery_required) id else null };
    }

    pub fn captureInstallationCredential(self: *Runtime, generation: u64, server_id: []const u8, name: []const u8, secret: []u8) Error!configuration.ManagementOutcome {
        defer std.crypto.secureZero(u8, secret);
        const management = self.mutableManagement(generation, server_id) orelse return self.generationOutcome(generation);
        var preparation = try management.prepareCaptureInstallationCredential(generation, server_id, name, secret);
        return self.commitPreparedMutation(&preparation, .save_secret);
    }

    pub fn installationConnectionFailed(self: *const Runtime, server_id: []const u8) bool {
        const management = if (self.state.management) |*value| value else return false;
        const registry = management.desiredRegistry() orelse return false;
        const manifest = management.runtime_manifest orelse return false;
        if (manifest.targetFor(server_id, registry, management.limits)) |target| for (management.convergence.results.items) |result| {
            if (std.mem.eql(u8, result.target.id(), server_id) and std.mem.eql(u8, &result.target.fingerprint, &target.fingerprint) and result.outcome != .pending and result.outcome != .waiting_auth) return true;
        };
        return false;
    }

    pub fn updateInstallation(self: *Runtime, expected_generation: u64, input: configuration.InstallationUpdate) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, null) orelse return self.generationOutcome(expected_generation);
        var preparation = try management.prepareInstallationUpdate(expected_generation, input);
        const outcome = try self.commitPreparedMutation(&preparation, null);
        if (outcome == .saved or outcome == .saved_recovery_required) {
            self.updateAdmissionDeadline();
            self.expireAdmission();
        }
        return outcome;
    }

    pub fn cancelInstallation(self: *Runtime, server_id: []const u8, revision: u64) Error!configuration.ManagementOutcome {
        const management = if (self.state.management) |*value| value else return .rejected;
        if (management.desiredRegistry()) |registry| if (state_module.findMcpServer(registry.servers, server_id)) |server| if (server.installation) |operation| {
            if (operation.phase == .cancelled) {
                if (operation.stop_pending and !self.catalogBoundaryBusy() and self.state.authorization_operation == null)
                    return self.setServerEnabled(registry.generation, .{ .server_id = server_id, .enabled = false });
                return .unchanged;
            }
        };
        var prepared = switch (try management.prepareInstallationCancellation(server_id, revision)) {
            .rejected => return .rejected,
            .prepared => |value| value,
        };
        defer prepared.deinit();
        // Selection creation uses only our immutable Activation and local copies.
        // It never calls Runtime apply, refresh, or waits on a worker.
        var candidate = try self.admissionForTarget(prepared.target());
        var candidate_owned = true;
        defer if (candidate_owned) candidate.deinit();
        const outcome = try management.commitPreparedOperationState(&prepared);
        switch (outcome) {
            .saved => {
                self.installCommittedDesired(candidate);
                candidate_owned = false;
                self.updateAdmissionDeadline();
                self.expireAdmission();
                self.markChanged();
            },
            .indeterminate => {
                policy.blockAdmission(&self.state, .persistence_outcome_unknown);
                self.markChanged();
            },
            else => {},
        }
        return outcome;
    }

    /// Observe the exact current formal catalog, then commit its initial grant
    /// and a prepared Admission together. No subsequent discovery can expand it.
    fn installationHasAdmission(self: *const Runtime, server_id: []const u8) bool {
        if (self.state.admission != .ready or self.admissionExpired()) return false;
        const selection = self.state.admission.ready.selection orelse return false;
        for (selection.selectedTools()) |tool| if (std.mem.eql(u8, tool.server_id, server_id)) return true;
        return false;
    }

    pub fn installationReady(self: *const Runtime, server_id: []const u8) bool {
        const management = if (self.state.management) |*value| value else return false;
        const registry = management.desiredRegistry() orelse return false;
        const server = state_module.findMcpServer(registry.servers, server_id) orelse return false;
        const operation = server.installation orelse return false;
        return operation.phase == .ready and operation.initial_grant_completed and self.installationHasAdmission(server_id);
    }

    pub fn finishInstallation(self: *Runtime, server_id: []const u8, revision: u64, elapsed_ms: u32) Error!configuration.ManagementOutcome {
        const management = if (self.state.management) |*value| value else return .rejected;
        const registry = management.desiredRegistry() orelse return .rejected;
        const server = state_module.findMcpServer(registry.servers, server_id) orelse return .rejected;
        const operation = server.installation orelse return .rejected;
        if (operation.revision != revision or operation.phase != .connecting or self.state.runtime_uncertain or self.state.activation_failed or self.catalogBoundaryBusy()) return .rejected;
        const manifest = management.runtime_manifest orelse return .rejected;
        const loaded = for (manifest.entries) |entry| {
            if (entry.state == .loaded and std.mem.eql(u8, entry.id, server_id) and std.mem.eql(u8, &entry.state.loaded, &configuration.runtimeDescriptorFingerprint(server))) break true;
        } else false;
        if (!loaded) return .rejected;
        const activation = self.state.activation orelse return .rejected;
        const health = for (activation.serverHealth()) |value| {
            if (std.mem.eql(u8, value.id, server_id)) break value;
        } else return .rejected;
        if (health.state != .ready or health.issue_count != 0) return .rejected;
        const catalog = for (activation.catalogServers()) |value| {
            if (std.mem.eql(u8, &value.binding_identity, &health.binding_identity)) break value;
        } else return .rejected;
        const age = self.admissionCatalogAgeMs() orelse return .rejected;
        if (!catalog.fresh or catalog.ttl_remaining_ms <= age) return .rejected;
        var tools: std.array_list.Managed([]const u8) = .init(self.allocator);
        defer tools.deinit();
        for (activation.catalogTools()) |tool| {
            if (std.mem.eql(u8, &tool.binding_identity, &health.binding_identity)) try tools.append(tool.name);
        }
        if (tools.items.len > management.limits.max_tools_per_server) return .rejected;
        const usable = if (operation.initial_grant_pending) tools.items.len != 0 else blk: {
            for (tools.items) |tool| for (server.tools) |allowed| {
                if (std.mem.eql(u8, tool, allowed)) break :blk true;
            };
            break :blk false;
        };
        // First commit the exact grant while retaining the connecting phase.
        // After restart the same set is reused, never recaptured from new tools.
        if (operation.initial_grant_pending and usable) return self.updateInstallation(registry.generation, .{
            .server_id = server_id,
            .expected_revision = revision,
            .phase = .connecting,
            .active_elapsed_ms = elapsed_ms,
            .initial_tools = tools.items,
        });
        if (usable and !self.installationHasAdmission(server_id)) return .rejected;
        return self.updateInstallation(registry.generation, .{
            .server_id = server_id,
            .expected_revision = revision,
            .phase = if (usable) .ready else .no_tools,
            .active_elapsed_ms = elapsed_ms,
            .initial_tools = if (operation.initial_grant_pending) tools.items else null,
        });
    }

    pub fn createHttpServer(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.CreateHttpServerInput,
    ) Error!configuration.CreateResult {
        const management = self.mutableManagement(expected_generation, null) orelse
            return .{ .outcome = self.generationOutcome(expected_generation) };
        var preparation = try management.prepareCreateHttpServer(expected_generation, input);
        return self.commitPreparedCreate(&preparation);
    }

    pub fn prepareHttpDraft(self: *Runtime, expected_generation: u64, display_name: []const u8, endpoint: []const u8) Error!?configuration.Preparation {
        const management = self.mutableManagement(expected_generation, null) orelse return null;
        return management.prepareHttpDraft(expected_generation, display_name, endpoint);
    }

    pub fn prepareHttpDraftCreate(self: *Runtime, expected_generation: u64, name: []const u8, endpoint: []const u8, headers: []const configuration.HttpDraftHeader) Error!configuration.MutationPreparation {
        const management = self.mutableManagement(expected_generation, null) orelse return .rejected;
        return management.prepareHttpDraftCreate(expected_generation, name, endpoint, headers);
    }

    pub fn commitHttpDraftCreate(self: *Runtime, generation: u64, draft: *configuration.MutationPreparation) Error!configuration.CreateResult {
        if (self.mutableManagement(generation, null) == null) {
            draft.deinit();
            return .{ .outcome = self.generationOutcome(generation) };
        }
        defer draft.* = .rejected;
        return self.commitPreparedCreate(draft);
    }

    pub fn createOauthHttpServer(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.CreateOauthHttpServerInput,
    ) Error!configuration.CreateResult {
        const management = self.mutableManagement(expected_generation, null) orelse
            return .{ .outcome = self.generationOutcome(expected_generation) };
        var preparation = try management.prepareCreateOauthHttpServer(
            expected_generation,
            input,
        );
        return self.commitPreparedCreate(&preparation);
    }

    pub fn createStdioServer(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.CreateStdioServerInput,
    ) Error!configuration.CreateResult {
        const management = self.mutableManagement(expected_generation, null) orelse
            return .{ .outcome = self.generationOutcome(expected_generation) };
        var preparation = try management.prepareCreateStdioServer(expected_generation, input);
        return self.commitPreparedCreate(&preparation);
    }

    pub fn updateHttpConnection(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.UpdateHttpConnectionInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareUpdateHttpConnection(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .update);
    }

    pub fn updateOauthHttpConnection(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.UpdateOauthHttpConnectionInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareUpdateOauthHttpConnection(
            expected_generation,
            input,
        );
        return self.commitPreparedMutation(&preparation, .update);
    }

    pub fn updateStdioConnection(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.UpdateStdioConnectionInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareUpdateStdioConnection(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .update);
    }

    pub fn captureStaticSecret(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.CaptureStaticSecretInput,
    ) Error!configuration.ManagementOutcome {
        defer std.crypto.secureZero(u8, input.secret);
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareCaptureStaticSecret(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .save_secret);
    }

    pub fn captureOauthClientSecret(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.CaptureOauthClientSecretInput,
    ) Error!configuration.ManagementOutcome {
        defer std.crypto.secureZero(u8, input.secret);
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareCaptureOauthClientSecret(
            expected_generation,
            input,
        );
        return self.commitPreparedMutation(&preparation, .save_secret);
    }

    pub fn captureOauthResource(self: *Runtime, expected_generation: u64, input: configuration.CaptureOauthResourceInput) Error!configuration.CaptureOauthResourceResult {
        defer std.crypto.secureZero(u8, input.resource);
        if (self.shutting_down or !policy.authorizationAt(&self.state, input.server_id, &.{.awaiting_consent})) return .{ .outcome = .rejected };
        const management = if (self.state.management) |*value| value else return .{ .outcome = .rejected };
        var prepared = try management.prepareCaptureOauthResource(expected_generation, input);
        const outcome = try self.commitPreparedMutation(&prepared, .update);
        var result: configuration.CaptureOauthResourceResult = .{ .outcome = outcome };
        if (outcome == .saved) {
            const registry = management.desiredRegistry() orelse return result;
            const server = state_module.findMcpServer(registry.servers, input.server_id) orelse return result;
            const resource = server.auth.oauth.?.pending_resource orelse return result;
            if (resource.identity.len != 35) return result;
            var identity: [35]u8 = undefined;
            @memcpy(&identity, resource.identity);
            result.identity = identity;
        }
        return result;
    }

    pub fn renameServer(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.RenameServerInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareRenameServer(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .rename);
    }

    pub fn approveConnection(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.ApproveConnectionInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareApproveConnection(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .approve);
    }

    pub fn setServerEnabled(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.SetServerEnabledInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareSetServerEnabled(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .set_enabled);
    }

    pub fn setAllowedTools(
        self: *Runtime,
        expected_generation: u64,
        input: configuration.SetAllowedToolsInput,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, input.server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareSetAllowedTools(expected_generation, input);
        return self.commitPreparedMutation(&preparation, .set_allowed_tools);
    }

    pub fn removeServer(
        self: *Runtime,
        expected_generation: u64,
        server_id: []const u8,
    ) Error!configuration.ManagementOutcome {
        const management = self.mutableManagement(expected_generation, server_id) orelse
            return self.generationOutcome(expected_generation);
        var preparation = try management.prepareRemoveServer(expected_generation, server_id);
        return self.commitPreparedMutation(&preparation, .delete);
    }

    fn mutableManagement(
        self: *Runtime,
        expected_generation: u64,
        server_id: ?[]const u8,
    ) ?*configuration.ManagementPort {
        if (self.shutting_down or self.hasBlockingRefreshJob()) return null;
        if (server_id) |id| if (policy.serverMutationBusy(&self.state, id)) return null;
        const management = if (self.state.management) |*value| value else return null;
        if (!policy.expectedGenerationMatches(management, expected_generation)) return null;
        if (!self.cancelQueuedAutoRetry()) return null;
        return management;
    }

    fn generationOutcome(
        self: *const Runtime,
        expected_generation: u64,
    ) configuration.ManagementOutcome {
        if (self.shutting_down or self.hasBlockingRefreshJob()) return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        if (!policy.expectedGenerationMatches(management, expected_generation))
            return .stale_generation;
        return .rejected;
    }

    fn commitPreparedCreate(self: *Runtime, preparation: *configuration.MutationPreparation) Error!configuration.CreateResult {
        const identity: ?[configuration.created_identity_bytes]u8 = switch (preparation.*) {
            .prepared => |*mutation| identity: {
                // Creation appends its generated server to the prepared target.
                const servers = mutation.target().servers;
                const id = servers[servers.len - 1].id;
                std.debug.assert(id.len == configuration.created_identity_bytes);
                break :identity id[0..configuration.created_identity_bytes].*;
            },
            else => null,
        };
        const outcome = try self.commitPreparedMutation(preparation, .create);
        return .{ .outcome = outcome, .server_id = if (outcome == .saved or outcome == .saved_recovery_required) identity else null };
    }

    /// The configuration changes a user asks for, as their failure record
    /// names them.
    pub const ChangeOperation = enum { create, install, update, rename, set_enabled, set_allowed_tools, delete, save_secret, approve };

    /// Records once a configuration change the user asked for that was not
    /// saved: where it stopped and why. A change refused for what the user
    /// entered, or because the store was already blocked, leaves no record.
    fn recordChangeFailure(self: *const Runtime, operation: ChangeOperation, failure: configuration.CommitFailure) void {
        const sink = self.ports.log_sink orelse return;
        sink.record(.@"error", .@"mcp.operation_failed", .{
            .operation = operation,
            .stage = failure.stage,
            .@"error" = failure.err,
            .origin = failure.origin,
        });
    }

    /// `operation` names a change the user asked for; flows the Runtime
    /// drives itself, such as authorization, pass null and are recorded by
    /// their own result.
    fn commitPreparedMutation(
        self: *Runtime,
        preparation: *configuration.MutationPreparation,
        operation: ?ChangeOperation,
    ) Error!configuration.ManagementOutcome {
        switch (preparation.*) {
            .unchanged => return .unchanged,
            .rejected => return .rejected,
            .prepared => |*mutation| {
                defer mutation.deinit();
                if (self.state.configuration_apply_state == .applying) return .rejected;
                var candidate = try self.admissionForTarget(mutation.target());
                var candidate_owned = true;
                defer if (candidate_owned) candidate.deinit();
                const management = &self.state.management.?;
                var failure: ?configuration.CommitFailure = null;
                const outcome = try management.commitPreparedMutation(mutation, &failure);
                const reported_outcome = if (outcome == .saved_recovery_required and
                    management.inspect().health == .outcome_unknown)
                    configuration.ManagementOutcome.indeterminate
                else
                    outcome;
                switch (reported_outcome) {
                    .saved, .saved_recovery_required => {
                        self.installCommittedDesired(candidate);
                        self.state.connection_test = null;
                        candidate_owned = false;
                        self.markChanged();
                    },
                    .indeterminate => {
                        self.state.connection_test = null;
                        policy.blockAdmission(&self.state, .persistence_outcome_unknown);
                        self.markChanged();
                    },
                    .rejected => {
                        if (operation) |known| if (failure) |stopped| self.recordChangeFailure(known, stopped);
                        if (management.inspect().health != .ready) {
                            policy.blockAdmissionForCurrentState(&self.state);
                            self.markChanged();
                        }
                    },
                    .unchanged, .stale_generation => unreachable,
                }
                return reported_outcome;
            },
        }
    }

    fn admissionForTarget(self: *Runtime, target: configuration.RegistryWire) Error!state_module.McpAdmissionAuthority {
        const management = &self.state.management.?;
        const manifest = if (management.runtime_manifest) |*value| value else return .{ .blocked = .alignment_unknown };
        if (self.state.runtime_uncertain or self.state.activation_failed)
            return .{ .blocked = .activation_unavailable };
        const activation = self.state.activation orelse {
            if (management.runtimeAlignmentFor(target) == .restart_required) return .{ .blocked = .pending_restart };
            for (manifest.entries) |entry|
                if (entry.state == .loaded) return .{ .blocked = .activation_unavailable };
            return .{ .ready = .{ .selection = null, .catalog_generation = null } };
        };
        const health = activation.serverHealth();
        const allowlists = try self.allocator.alloc(agent.McpServerAllowlist, health.len);
        defer self.allocator.free(allowlists);
        var matched_source = false;
        for (health, allowlists) |server, *allowlist| {
            const desired = state_module.findMcpServer(target.servers, server.id);
            var tools: []const []const u8 = &.{};
            if (desired) |current| {
                for (manifest.entries) |entry| {
                    if (entry.state == .loaded and std.mem.eql(u8, entry.id, server.id) and
                        std.mem.eql(u8, &entry.state.loaded, &configuration.runtimeDescriptorFingerprint(current)))
                    {
                        tools = policy.serverToolsForAdmission(target, current);
                        matched_source = matched_source or configuration.runtimeLoadEligible(current, management.limits);
                        break;
                    }
                }
            }
            allowlist.* = .{ .id = server.id, .tools = tools };
        }
        if (!matched_source) {
            if (management.runtimeAlignmentFor(target) == .restart_required) return .{ .blocked = .pending_restart };
        }
        return .{ .ready = .{
            .selection = try self.ports.catalog.createAdmissionSelection(activation, allowlists),
            .catalog_generation = activation.catalogGeneration(),
        } };
    }

    /// Accept versioned authentication observations. A bare HTTP rejection is
    /// retained for explicit recovery; only challenge/expiry can retire a grant.
    pub fn requireOauthReauthorization(
        self: *Runtime,
        failure: state_module.McpRuntimeAuthorizationFailure,
    ) Error!state_module.McpRuntimeAuthorizationFailureOutcome {
        if (self.shutting_down) return .rejected;
        if (self.refresh_job != null or self.state.configuration_apply_state == .applying) {
            self.runtime_auth_delivery_pending = true;
            return .pending;
        }
        if (self.state.authorization_operation) |operation|
            if (std.mem.eql(u8, operation.server_id, failure.server_id)) {
                self.runtime_auth_delivery_pending = true;
                return .pending;
            };
        const management = if (self.state.management) |*value| value else return .rejected;
        const trusted_challenge_scopes: []const []const u8 = if (failure.challenge_scopes_complete and
            configuration.validOauthScopeSet(failure.challenge_scopes, management.limits))
            failure.challenge_scopes
        else
            &.{};
        if (management.inspect().health != .ready) return .rejected;
        const registry = management.desiredRegistry() orelse return .rejected;
        if (registry.oauth_operation) |operation|
            if (std.mem.eql(u8, operation.server_id, failure.server_id))
                return .rejected;
        const server = state_module.findMcpServer(registry.servers, failure.server_id) orelse
            return .stale;
        if (!std.mem.eql(u8, &failure.source_fingerprint, &configuration.runtimeDescriptorFingerprint(server))) return .stale;
        // Disabled sources cannot enter reauthorization. Their retained
        // transports may still report failures; consume those as inapplicable.
        if (!server.enabled) return .stale;
        const oauth = server.auth.oauth orelse return .stale;
        const consent = oauth.consent orelse return .stale;
        if (consent.epoch != failure.consent_epoch) return .stale;
        if (failure.reason == .http_rejection) {
            const grant = oauth.grant orelse return .stale;
            if (!std.mem.eql(u8, oauth.status, "ready") or grant.token_revision != failure.token_revision) return .stale;
            const manifest = management.runtime_manifest orelse return .rejected;
            const target = manifest.targetFor(server.id, registry, management.limits) orelse configuration.RuntimeApplyTarget.init(server.id, server, .replace);
            try management.convergence.recordHttpAuthRejection(self.allocator, target);
            self.finishConvergence();
            self.markChanged();
            return .applied;
        }
        if (failure.reason == .expired_grant) {
            const grant = oauth.grant orelse return .stale;
            const expiry = grant.expires_at_unix_ms orelse return .stale;
            const now_ms = self.ports.unix_clock.nowMs() orelse return .rejected;
            if (now_ms < expiry or grant.token_revision != failure.token_revision) return .stale;
        }
        const scope_step_up = policy.scopeSetAddsRequirement(
            consent.scopes,
            trusted_challenge_scopes,
        );
        if (std.mem.eql(u8, oauth.status, "reauth_required")) {
            var pending = if (trusted_challenge_scopes.len != 0)
                try policy.preparePendingReauthorization(
                    self.allocator,
                    &self.state,
                    server.id,
                    consent.epoch,
                    trusted_challenge_scopes,
                    management.limits.max_oauth_scopes,
                )
            else
                null;
            if (pending) |*replacement| {
                policy.installPendingReauthorization(&self.state, replacement);
                self.markChanged();
            }
            return .applied;
        }
        const grant = oauth.grant orelse return .stale;
        if (!std.mem.eql(u8, oauth.status, "ready") or
            grant.consent_epoch != consent.epoch or
            failure.token_revision > grant.token_revision or
            (!scope_step_up and failure.token_revision != grant.token_revision))
            return .stale;
        var pending = if (trusted_challenge_scopes.len != 0)
            try policy.preparePendingReauthorization(
                self.allocator,
                &self.state,
                server.id,
                consent.epoch,
                trusted_challenge_scopes,
                management.limits.max_oauth_scopes,
            )
        else
            null;
        var pending_owned = pending != null;
        defer if (pending_owned) pending.?.deinit();
        var preparation = try management.prepareRequireOauthReauthorization(
            registry.generation,
            .{
                .server_id = server.id,
                .consent_epoch = consent.epoch,
                .token_revision = grant.token_revision,
            },
        );
        const result: state_module.McpRuntimeAuthorizationFailureOutcome = switch (try self.commitPreparedMutation(&preparation, null)) {
            .saved, .saved_recovery_required => .applied,
            .indeterminate => .persistence_outcome_unknown,
            .rejected => .rejected,
            .unchanged, .stale_generation => unreachable,
        };
        if (result != .rejected) if (pending) |*replacement| {
            policy.installPendingReauthorization(&self.state, replacement);
            pending_owned = false;
            self.markChanged();
        };
        return result;
    }

    pub fn beginAuthorization(
        self: *Runtime,
        expected_generation: u64,
        server_id: []const u8,
        operation_id: []const u8,
    ) Error!?state_module.McpAuthorizationStart {
        if (operation_id.len == 0 or
            !self.canBeginAuthorization(expected_generation, server_id)) return null;
        const management = if (self.state.management) |*value| value else return null;
        const registry = management.desiredRegistry() orelse return null;
        const server = state_module.findMcpServer(registry.servers, server_id) orelse return null;
        const oauth = server.auth.oauth orelse return null;
        if (!self.cancelQueuedAutoRetry()) return null;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const consent_scopes = if (oauth.consent) |consent| consent.scopes else &.{};
        const pending_scopes = if (oauth.consent) |consent|
            policy.pendingReauthorizationScopes(&self.state, server.id, consent.epoch)
        else
            &.{};
        const owned_operation_id = try owned.dupe(u8, operation_id);
        const owned_server_id = try owned.dupe(u8, server.id);
        const owned_endpoint = try owned.dupe(u8, configuration.endpointDisplay(server.transport));
        const private_endpoint = try configuration.ownSensitiveEndpoint(&arena, server.transport.sensitive_endpoint);
        const owned_registration_kind = try owned.dupe(u8, oauth.registration.kind);
        const owned_client_id = if (oauth.registration.client_id) |value|
            try owned.dupe(u8, value)
        else
            null;
        const owned_auth_method = if (oauth.registration.token_endpoint_auth_method) |value|
            try owned.dupe(u8, value)
        else
            null;
        const owned_additional_scopes = try state_module.ownMcpScopeUnion(
            owned,
            consent_scopes,
            pending_scopes,
            management.limits.max_oauth_scopes,
        );
        const result: state_module.McpAuthorizationStart = .{
            .arena = arena,
            .operation_id = owned_operation_id,
            .server_id = owned_server_id,
            .endpoint = owned_endpoint,
            .private_endpoint = private_endpoint,
            .registration_kind = owned_registration_kind,
            .client_id = owned_client_id,
            .token_endpoint_auth_method = owned_auth_method,
            .additional_scopes = owned_additional_scopes,
        };
        const operation_server_id = try self.allocator.dupe(u8, server.id);
        errdefer self.allocator.free(operation_server_id);
        const operation_identity = try self.allocator.dupe(u8, operation_id);
        self.removeAuthorizationFailure(server.id);
        self.state.authorization_operation = .{
            .phase = .discovering,
            .server_id = operation_server_id,
            .operation_id = operation_identity,
        };
        self.rearmRefreshTimer();
        self.markChanged();
        return result;
    }

    /// Begins an authorization under an operation id MCP mints from the
    /// Host's entropy; null when none is available.
    pub fn beginAuthorizationOperation(
        self: *Runtime,
        io: std.Io,
        expected_generation: u64,
        server_id: []const u8,
    ) Error!?state_module.McpAuthorizationStart {
        var entropy: [16]u8 = undefined;
        std.Io.randomSecure(io, &entropy) catch return null;
        const hex = std.fmt.bytesToHex(entropy, .lower);
        var operation_storage: [25]u8 = undefined;
        const operation_id = std.fmt.bufPrint(&operation_storage, "mcp-auth-{s}", .{hex[0..16]}) catch unreachable;
        return self.beginAuthorization(expected_generation, server_id, operation_id);
    }

    pub fn canBeginAuthorization(
        self: *const Runtime,
        expected_generation: u64,
        server_id: []const u8,
    ) bool {
        if (self.shutting_down) return false;
        const management = if (self.state.management) |*value| value else return false;
        if (!policy.expectedGenerationMatches(management, expected_generation)) return false;
        const registry = management.desiredRegistry() orelse return false;
        const server = state_module.findMcpServer(registry.servers, server_id) orelse return false;
        return policy.canAuthorizeServer(&self.state, self.hasBlockingRefreshJob(), server);
    }

    pub fn advanceAuthorization(
        self: *Runtime,
        operation_id: []const u8,
        phase: state_module.McpAuthorizationPhase,
    ) bool {
        if (self.shutting_down) return false;
        const operation = if (self.state.authorization_operation) |*value| value else return false;
        if (!std.mem.eql(u8, operation.operation_id, operation_id) or
            !policy.validAuthorizationTransition(operation.phase, phase))
            return false;
        operation.phase = phase;
        self.markChanged();
        return true;
    }

    /// Ends the operation. A failure is kept for the server as a
    /// process-local fact; keeping it is best effort and never blocks the
    /// finish.
    pub fn finishAuthorization(
        self: *Runtime,
        operation_id: []const u8,
        failure: ?state_module.McpAuthorizationFailure,
    ) bool {
        const operation = if (self.state.authorization_operation) |*value| value else return false;
        if (!std.mem.eql(u8, operation.operation_id, operation_id)) return false;
        if (failure) |value| self.recordAuthorizationFailure(operation.server_id, value);
        operation.deinit(self.allocator);
        self.state.authorization_operation = null;
        self.releaseBoundary();
        self.markChanged();
        return true;
    }

    fn recordAuthorizationFailure(
        self: *Runtime,
        server_id: []const u8,
        failure: state_module.McpAuthorizationFailure,
    ) void {
        self.removeAuthorizationFailure(server_id);
        // Drop records of servers that no longer exist; at most one record
        // per current server remains.
        const registry = if (self.state.management) |*management| management.desiredRegistry() else null;
        var index: usize = 0;
        while (index < self.state.authorization_failures.items.len) {
            const record = &self.state.authorization_failures.items[index];
            const current = if (registry) |value| state_module.findMcpServer(value.servers, record.server_id) != null else false;
            if (current) {
                index += 1;
                continue;
            }
            record.deinit(self.allocator);
            _ = self.state.authorization_failures.swapRemove(index);
        }
        var record = state_module.McpAuthorizationFailureRecord.init(self.allocator, server_id, failure) catch return;
        self.state.authorization_failures.append(self.allocator, record) catch record.deinit(self.allocator);
    }

    fn removeAuthorizationFailure(self: *Runtime, server_id: []const u8) void {
        for (self.state.authorization_failures.items, 0..) |*record, index| {
            if (!std.mem.eql(u8, record.server_id, server_id)) continue;
            record.deinit(self.allocator);
            _ = self.state.authorization_failures.swapRemove(index);
            return;
        }
    }

    pub fn authorizeOauth(
        self: *Runtime,
        plan: state_module.McpOauthAuthorizationPlan,
    ) Error!state_module.McpOauthAuthorizationOutcome {
        if (self.shutting_down or plan.attempt_id == 0 or
            self.refresh_job != null or
            self.state.configuration_apply_state == .applying)
            return .rejected;
        if (!policy.authorizationAt(
            &self.state,
            plan.server_id,
            &.{ .awaiting_consent, .registering },
        )) return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        if (management.inspect().health != .ready) return .rejected;
        const before = management.desiredRegistry() orelse return .rejected;
        if (before.oauth_operation != null) return .rejected;
        const before_server = state_module.findMcpServer(before.servers, plan.server_id) orelse
            return .rejected;
        const before_oauth = before_server.auth.oauth orelse return .rejected;
        const consent_already_bound = if (before_oauth.consent) |consent|
            std.mem.eql(u8, before_oauth.status, "awaiting_tokens") and
                std.mem.eql(u8, consent.issuer, plan.issuer) and
                configuration.consentResourceMatches(consent, plan.resource, plan.private_resource_identity) and
                std.mem.eql(u8, consent.redirect_uri, plan.redirect_uri) and
                textSetsEqual(consent.scopes, plan.scopes)
        else
            false;
        if (!consent_already_bound) {
            var preparation = try management.prepareOauthConsent(
                before.generation,
                .{
                    .server_id = plan.server_id,
                    .resource = plan.resource,
                    .private_resource_identity = plan.private_resource_identity,
                    .issuer = plan.issuer,
                    .scopes = plan.scopes,
                    .redirect_uri = plan.redirect_uri,
                },
            );
            switch (try self.commitPreparedMutation(&preparation, null)) {
                .saved, .saved_recovery_required => {},
                .indeterminate => return .persistence_outcome_unknown,
                .unchanged, .stale_generation, .rejected => return .rejected,
            }
        }
        const current = management.desiredRegistry() orelse return .rejected;
        const server = state_module.findMcpServer(current.servers, plan.server_id) orelse
            return .rejected;
        const oauth = server.auth.oauth orelse return .rejected;
        const consent = oauth.consent orelse return .rejected;
        const client_id = oauth.registration.client_id orelse return .rejected;
        if (!std.mem.eql(u8, oauth.status, "awaiting_tokens") or
            !std.mem.eql(u8, consent.issuer, plan.issuer) or
            !configuration.consentResourceMatches(consent, plan.resource, plan.private_resource_identity) or
            !std.mem.eql(u8, consent.redirect_uri, plan.redirect_uri) or
            !textSetsEqual(consent.scopes, plan.scopes))
            return .rejected;
        return .{ .ready = .{
            .attempt_id = plan.attempt_id,
            .server_id = server.id,
            .issuer = consent.issuer,
            .resource = consent.resource,
            .private_resource = consent.private_resource,
            .scopes = consent.scopes,
            .redirect_uri = consent.redirect_uri,
            .client_id = client_id,
        } };
    }

    pub fn beginOauthDynamicRegistration(
        self: *Runtime,
        consent: configuration.OauthConsentInput,
    ) Error!state_module.McpOauthOperationBeginOutcome {
        if (self.shutting_down or self.refresh_job != null or
            !policy.authorizationAt(&self.state, consent.server_id, &.{.awaiting_consent}))
            return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        const desired = management.desiredRegistry() orelse return .rejected;
        var preparation = switch (try management.prepareBeginDynamicRegistration(
            desired.generation,
            .{ .consent = consent },
        )) {
            .rejected => return .rejected,
            .prepared => |prepared| prepared,
        };
        defer preparation.deinit();
        return self.commitOauthOperationBegin(&preparation);
    }

    pub fn completeOauthDynamicRegistration(
        self: *Runtime,
        input: configuration.CompleteDynamicRegistrationInput,
    ) Error!configuration.ManagementOutcome {
        defer if (input.client_secret) |secret| std.crypto.secureZero(u8, secret);
        if (self.shutting_down or self.refresh_job != null or
            !policy.authorizationAt(&self.state, input.server_id, &.{.registering}))
            return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        var preparation = try management.prepareCompleteDynamicRegistration(input);
        const outcome = try self.commitPreparedMutation(&preparation, null);
        switch (outcome) {
            .saved, .saved_recovery_required => self.releaseBoundary(),
            else => {},
        }
        return outcome;
    }

    pub fn beginOauthCodeExchange(
        self: *Runtime,
        server_id: []const u8,
    ) Error!state_module.McpOauthCodeExchangeBeginOutcome {
        if (self.shutting_down or self.refresh_job != null or
            self.state.configuration_apply_state == .applying or
            !policy.authorizationAt(&self.state, server_id, &.{.awaiting_browser}))
            return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        const desired = management.desiredRegistry() orelse return .rejected;
        var preparation = switch (try management.prepareBeginCodeExchange(
            desired.generation,
            .{ .server_id = server_id },
        )) {
            .rejected => return .rejected,
            .prepared => |prepared| prepared,
        };
        defer preparation.deinit();
        const outcome = try self.commitOauthOperationBegin(&preparation);
        const handle = switch (outcome) {
            .started => |value| value,
            .rejected => return .rejected,
            .persistence_outcome_unknown => return .persistence_outcome_unknown,
        };
        const current = management.desiredRegistry() orelse return .rejected;
        const server = state_module.findMcpServer(current.servers, server_id) orelse return .rejected;
        const oauth = server.auth.oauth orelse return .rejected;
        const consent = oauth.consent orelse return .rejected;
        return .{ .started = .{
            .operation = handle,
            .issuer = consent.issuer,
            .client_id = oauth.registration.client_id orelse return .rejected,
            .token_endpoint_auth_method = oauth.registration.token_endpoint_auth_method orelse
                return .rejected,
            .client_secret_ref = oauth.registration.client_secret_ref,
            .resource = consent.resource,
            .private_resource = consent.private_resource,
            .redirect_uri = consent.redirect_uri,
        } };
    }

    pub fn completeOauthCodeExchange(
        self: *Runtime,
        input: configuration.CompleteCodeExchangeInput,
    ) Error!configuration.ManagementOutcome {
        defer std.crypto.secureZero(u8, input.access_token);
        defer if (input.refresh_token) |secret| std.crypto.secureZero(u8, secret);
        if (self.shutting_down or self.refresh_job != null or
            !policy.authorizationAt(&self.state, input.server_id, &.{.exchanging}))
            return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        var preparation = try management.prepareCompleteCodeExchange(input);
        const outcome = try self.commitPreparedMutation(&preparation, null);
        switch (outcome) {
            .saved, .saved_recovery_required => self.releaseBoundary(),
            else => {},
        }
        return outcome;
    }

    fn commitOauthOperationBegin(
        self: *Runtime,
        preparation: *configuration.PreparedOperationState,
    ) Error!state_module.McpOauthOperationBeginOutcome {
        if (self.state.runtime_uncertain) return .rejected;
        var reduced = try self.admissionForTarget(preparation.target());
        var reduced_owned = true;
        defer if (reduced_owned) reduced.deinit();
        // A blocked authority already grants no new MCP access. Requiring a
        // ready catalog here would deadlock token renewal after catalog/auth
        // failure; the marker must atomically preserve that reduced state.
        const management = &self.state.management.?;
        switch (try management.commitPreparedOperationState(preparation)) {
            .saved => {
                self.ports.timer.cancel();
                self.installCommittedDesired(reduced);
                reduced_owned = false;
                self.markChanged();
                const registry = management.desiredRegistry() orelse return .rejected;
                const operation = registry.oauth_operation orelse return .rejected;
                return .{ .started = .{
                    .id = operation.id,
                    .server_id = operation.server_id,
                } };
            },
            .indeterminate => {
                self.ports.timer.cancel();
                policy.blockAdmission(&self.state, .persistence_outcome_unknown);
                self.markChanged();
                return .persistence_outcome_unknown;
            },
            .rejected => return .rejected,
            .unchanged, .stale_generation, .saved_recovery_required => unreachable,
        }
    }

    pub fn beginOauthRefresh(
        self: *Runtime,
        server_id: []const u8,
    ) Error!state_module.McpOauthRefreshBeginOutcome {
        if (self.shutting_down or self.state.runtime_uncertain or !self.state.committed or self.refresh_job != null or
            self.state.configuration_apply_state == .applying)
            return .rejected;
        if (self.state.authorization_operation) |operation|
            if (std.mem.eql(u8, operation.server_id, server_id)) return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        const inspection = management.inspect();
        if (inspection.health != .ready) return .rejected;
        if (management.desiredRegistry().?.oauth_operation != null) return .rejected;
        var started = false;
        defer if (!started and management.inspect().health == .ready)
            management.oauth_schedule.deferServer(server_id, self.ports.unix_clock.nowMs());
        const desired = management.desiredRegistry() orelse return .rejected;
        const server = state_module.findMcpServer(desired.servers, server_id) orelse return .rejected;
        if (!policy.runtimeOauthRefreshEligible(&self.state, server)) return .rejected;
        var preparation = switch (try management.prepareBeginRefresh(
            desired.generation,
            .{ .server_id = server_id, .retained_member = !server.enabled },
        )) {
            .rejected => return .rejected,
            .prepared => |prepared| prepared,
        };
        defer preparation.deinit();
        var binding = try policy.buildOauthRefreshBinding(self.allocator, preparation.target(), policy.runtimeOauthBinding(&self.state, server));
        var binding_owned = true;
        defer if (binding_owned) binding.deinit();
        return switch (try self.commitOauthOperationBegin(&preparation)) {
            .started => ready: {
                binding_owned = false;
                started = true;
                break :ready .{ .started = binding };
            },
            .rejected => .rejected,
            .persistence_outcome_unknown => .persistence_outcome_unknown,
        };
    }

    pub fn completeOauthRefresh(
        self: *Runtime,
        input: configuration.CompleteRefreshInput,
        runtime_commit: state_module.McpOauthRuntimeCommit,
    ) Error!configuration.ManagementOutcome {
        defer std.crypto.secureZero(u8, input.access_token);
        defer if (input.refresh_token) |secret| std.crypto.secureZero(u8, secret);
        if (self.shutting_down or self.refresh_job != null) return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        var preparation = try management.prepareCompleteRefresh(input);
        switch (preparation) {
            .unchanged, .rejected => return .rejected,
            .prepared => |*mutation| {
                defer mutation.deinit();
                var candidate = try self.admissionForTarget(mutation.target());
                var candidate_owned = true;
                defer if (candidate_owned) candidate.deinit();
                const outcome = try management.commitPreparedMutation(mutation, null);
                const reported_outcome = if (outcome == .saved_recovery_required and
                    management.inspect().health == .outcome_unknown)
                    configuration.ManagementOutcome.indeterminate
                else
                    outcome;
                switch (reported_outcome) {
                    .saved, .saved_recovery_required => {
                        runtime_commit.commit();
                        self.installCommittedDesired(candidate);
                        candidate_owned = false;
                        self.releaseBoundary();
                        self.markChanged();
                    },
                    .indeterminate => {
                        policy.blockAdmission(&self.state, .persistence_outcome_unknown);
                        self.markChanged();
                    },
                    .rejected => if (management.inspect().health != .ready) {
                        policy.blockAdmissionForCurrentState(&self.state);
                        self.markChanged();
                    },
                    .unchanged, .stale_generation => unreachable,
                }
                return reported_outcome;
            },
        }
    }

    pub fn clearOauthOperation(
        self: *Runtime,
        operation_id: []const u8,
    ) Error!configuration.ManagementOutcome {
        if (self.shutting_down or self.refresh_job != null) return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        const operation = if (management.desiredRegistry()) |registry| registry.oauth_operation else null;
        const failed_server = if (operation) |marker|
            if (std.mem.eql(u8, marker.id, operation_id) and std.mem.eql(u8, marker.kind, "refresh"))
                try self.allocator.dupe(u8, marker.server_id)
            else
                null
        else
            null;
        defer if (failed_server) |server_id| self.allocator.free(server_id);
        var preparation = switch (try management.prepareClearOauthOperation(operation_id)) {
            .rejected => return .rejected,
            .prepared => |prepared| prepared,
        };
        defer preparation.deinit();
        var candidate = try self.admissionForTarget(preparation.target());
        var candidate_owned = true;
        defer if (candidate_owned) candidate.deinit();
        const outcome = try management.commitPreparedOperationState(&preparation);
        switch (outcome) {
            .saved => {
                self.installCommittedDesired(candidate);
                if (failed_server) |server_id| management.oauth_schedule.deferServer(server_id, self.ports.unix_clock.nowMs());
                candidate_owned = false;
                self.releaseBoundary();
                self.markChanged();
            },
            .indeterminate => {
                policy.blockAdmission(&self.state, .persistence_outcome_unknown);
                self.markChanged();
            },
            .rejected => {},
            .unchanged, .stale_generation, .saved_recovery_required => unreachable,
        }
        return outcome;
    }

    pub fn recoverOauthOperation(
        self: *Runtime,
        operation_id: []const u8,
    ) Error!configuration.ManagementOutcome {
        if (self.shutting_down or self.refresh_job != null) return .rejected;
        const management = if (self.state.management) |*value| value else return .rejected;
        var preparation = try management.prepareOauthOperationRecovery(operation_id);
        const outcome = try self.commitPreparedMutation(&preparation, null);
        switch (outcome) {
            .saved, .saved_recovery_required => self.releaseBoundary(),
            else => {},
        }
        return outcome;
    }

    pub fn nextOauthExpiry(self: *const Runtime) ?state_module.McpOauthExpiry {
        if (self.state.runtime_uncertain) return null;
        if (self.shutting_down or self.catalogBoundaryBusy()) return null;
        return policy.nextOauthExpiry(&self.state, self.ports.unix_clock.nowMs());
    }

    pub fn updateRefreshDeadline(self: *Runtime) void {
        self.state.catalog_observed_at_ms = null;
        self.state.refresh_deadline_ms = null;
        self.state.expiry_deadline_ms = null;
        const activation = self.state.activation orelse return;
        const now_ms = self.ports.timer.now() orelse {
            if (self.ports.timer.enabled) {
                self.state.refresh_schedule_failed = true;
                self.markChanged();
            }
            return;
        };
        const age_ms = activation.catalogAgeMs() orelse return;
        const observed_at_ms = std.math.sub(u64, now_ms, age_ms) catch return;
        self.state.refresh_not_before_ms = @max(self.state.refresh_not_before_ms orelse 0, observed_at_ms +| 1_000);
        self.state.refresh_deadline_ms = state_module.mcpRefreshDeadlineMs(
            activation.catalogServers(),
            observed_at_ms,
        );
        self.state.catalog_observed_at_ms = observed_at_ms;
        self.updateAdmissionDeadline();
        self.expireAdmission();
    }

    fn updateAdmissionDeadline(self: *Runtime) void {
        self.state.expiry_deadline_ms = null;
        const activation = self.state.activation orelse return;
        const observed_at_ms = self.state.catalog_observed_at_ms orelse return;
        var ttl_ms: ?u64 = null;
        if (self.state.admission == .ready) if (self.state.admission.ready.selection) |selection| {
            for (selection.selectedTools()) |tool| {
                const binding = for (activation.serverHealth()) |health| {
                    if (std.mem.eql(u8, health.id, tool.server_id)) break health.binding_identity;
                } else continue;
                for (activation.catalogServers()) |server| {
                    if (std.mem.eql(u8, &binding, &server.binding_identity) and server.fresh and server.ttl_remaining_ms != 0)
                        ttl_ms = @min(ttl_ms orelse server.ttl_remaining_ms, server.ttl_remaining_ms);
                }
            }
        };
        if (ttl_ms) |ttl|
            self.state.expiry_deadline_ms = std.math.add(u64, observed_at_ms, ttl) catch null;
    }

    fn admissionCatalogAgeMs(self: *const Runtime) ?u64 {
        const activation = self.state.activation orelse return null;
        const age = activation.catalogAgeMs() orelse return null;
        const observed = self.state.catalog_observed_at_ms orelse return age;
        const now = self.ports.timer.now() orelse return age;
        return @max(age, now -| observed);
    }

    /// Rebuild only from the already-published tool cap and still-fresh source
    /// proofs. This is a local Selection copy, with no refresh or new authority.
    fn narrowExpiredAdmission(self: *Runtime) Error!bool {
        if (self.state.admission != .ready) return false;
        const original = self.state.admission.ready.selection orelse return false;
        const activation = self.state.activation orelse return false;
        const age = self.admissionCatalogAgeMs() orelse return false;
        const desired = if (self.state.management) |*management| management.desiredRegistry() else null;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allowlists = @constCast(try policy.buildRefreshAllowlists(arena.allocator(), &self.state, desired));
        for (allowlists) |*allowlist| {
            const binding = for (activation.serverHealth()) |health| {
                if (std.mem.eql(u8, health.id, allowlist.id)) break health.binding_identity;
            } else {
                allowlist.tools = &.{};
                continue;
            };
            const fresh = for (activation.catalogServers()) |server| {
                if (std.mem.eql(u8, &binding, &server.binding_identity)) break server.fresh and age < server.ttl_remaining_ms;
            } else false;
            if (!fresh) {
                allowlist.tools = &.{};
                continue;
            }
            var count: usize = 0;
            const tools = @constCast(allowlist.tools);
            for (allowlist.tools) |tool| {
                const selected = for (original.selectedTools()) |entry| {
                    if (std.mem.eql(u8, entry.server_id, allowlist.id) and std.mem.eql(u8, entry.name, tool)) break true;
                } else false;
                if (selected) {
                    tools[count] = tool;
                    count += 1;
                }
            }
            allowlist.tools = tools[0..count];
        }
        const selection = (try self.ports.catalog.createAdmissionSelection(activation, allowlists)) orelse return false;
        policy.replaceAdmission(&self.state, .{ .ready = .{ .selection = selection, .catalog_generation = activation.catalogGeneration() } });
        self.updateAdmissionDeadline();
        return true;
    }

    pub fn admissionExpired(self: *const Runtime) bool {
        if (self.state.admission != .ready) return false;
        const expired = if (self.state.expiry_deadline_ms) |deadline|
            if (self.ports.timer.now()) |now_ms| now_ms >= deadline else false
        else
            false;
        return expired or !self.state.admissionFresh();
    }

    /// Cached management views must also age while admission is already
    /// blocked (for example after an apply rejection).
    pub fn catalogObservationExpired(self: *const Runtime) bool {
        const activation = self.state.activation orelse return false;
        const age = activation.catalogAgeMs() orelse return true;
        for (activation.catalogServers()) |server|
            if (server.fresh and age >= server.ttl_remaining_ms) return true;
        return false;
    }

    fn expireAdmission(self: *Runtime) void {
        if (self.admissionExpired()) {
            const narrowed = self.narrowExpiredAdmission() catch false;
            if (!narrowed) policy.blockAdmission(&self.state, .activation_unavailable);
            self.markChanged();
        }
    }

    pub fn syncFreshness(self: *Runtime) bool {
        self.observeOauthTime();
        const expired = self.admissionExpired();
        self.expireAdmission();
        if (!expired) return false;
        if (!self.state.refresh_paused)
            _ = self.queueRefresh(.ttl_expired, false, false) catch {};
        return true;
    }

    const PauseReason = state_module.RefreshPauseReason;

    fn pauseRefresh(self: *Runtime, reason: PauseReason, origin: log.Origin) void {
        if (self.state.refresh_paused) return;
        self.state.refresh_paused = true;
        self.state.refresh_pause_reason = reason;
        if (reason == .consecutive_failures) {
            self.state.refresh_pause_cooldown_ended_ms = self.ports.timer.now();
            self.state.refresh_pause_cooldown_failures = 0;
        } else {
            self.state.refresh_pause_cooldown_ended_ms = null;
            self.state.refresh_pause_cooldown_failures = 0;
        }
        // Lost connections wait out the pause and show reconnection stopped;
        // they carry on, with the attempts they had, once it lifts.
        if (self.state.connection_losses.items.len != 0) self.markChanged();
        if (self.ports.log_sink) |sink| sink.record(.@"error", .@"mcp.refresh_paused", .{
            .reason = reason,
            .failures = self.state.refresh_failures,
            .origin = origin,
        });
    }

    fn recordRefreshFailure(self: *Runtime, origin: log.Origin, is_cooldown_retry: bool) void {
        const was_paused_consecutive = self.state.refresh_paused and self.state.refresh_pause_reason == .consecutive_failures;
        self.state.refresh_failures +|= 1;
        // Retry a bounded series, then require cooldown-gated user activity,
        // an explicit refresh, or a new configuration.
        if (self.state.refresh_failures >= 5) {
            self.pauseRefresh(.consecutive_failures, origin);
            if (was_paused_consecutive and is_cooldown_retry) {
                self.state.refresh_pause_cooldown_ended_ms = self.ports.timer.now();
                self.state.refresh_pause_cooldown_failures = @min(
                    self.state.refresh_pause_cooldown_failures +| 1,
                    @as(u8, @intCast(ConnectionLoss.cooldown_delays_ms.len - 1)),
                );
            }
            self.state.refresh_pending = null;
            self.refresh_pending_auto_retry = false;
            self.refresh_pending_cooldown_retry = false;
            self.state.refresh_deadline_ms = null;
            return;
        }
        const now_ms = self.ports.timer.now() orelse return;
        const delay_ms = @as(u64, 1_000) << @as(u6, @intCast(self.state.refresh_failures - 1));
        self.state.refresh_deadline_ms = std.math.add(u64, now_ms, delay_ms) catch null;
        self.state.refresh_not_before_ms = self.state.refresh_deadline_ms;
    }

    fn releaseBoundary(self: *Runtime) void {
        self.rearmRefreshTimer();
        if (!self.runtime_auth_delivery_pending or self.shutting_down) return;
        if (self.ports.notifier.notify())
            self.runtime_auth_delivery_pending = false;
    }

    fn armRefreshRetry(self: *Runtime) void {
        if (self.shutting_down or !self.ports.timer.enabled) return;
        const now_ms = self.ports.timer.now() orelse return;
        const deadline_ms = std.math.add(u64, now_ms, 1_000) catch std.math.maxInt(u64);
        self.state.refresh_not_before_ms = deadline_ms;
        self.armRefreshAt(if (self.state.expiry_deadline_ms) |expiry|
            if (self.state.admissionFresh()) @min(expiry, deadline_ms) else deadline_ms
        else
            deadline_ms);
    }

    fn armRefreshAt(self: *Runtime, deadline_ms: u64) void {
        const failed = !self.ports.timer.armAt(deadline_ms);
        if (failed != self.state.refresh_schedule_failed) {
            self.state.refresh_schedule_failed = failed;
            self.markChanged();
        }
    }

    pub fn rearmRefreshTimer(self: *Runtime) void {
        self.ports.timer.cancel();
        if (self.shutting_down) return;
        self.expireAdmission();
        if (self.state.refresh_pending != null) {
            const started = self.startPendingRefresh() catch {
                self.armRefreshRetry();
                return;
            };
            if (!started and self.state.refresh_pending != null) {
                const now_ms = self.ports.timer.now() orelse return;
                // Busy transactions and running jobs have explicit completion
                // wakeups. Only time/capacity waits need a retry timer.
                if (self.catalogBoundaryBusy()) {
                    if (self.state.expiry_deadline_ms) |expiry| if (self.state.admissionFresh() and expiry > now_ms)
                        self.armRefreshAt(expiry);
                    return;
                }
                const retry = @max(self.state.refresh_not_before_ms orelse now_ms +| 1_000, now_ms +| 1);
                self.armRefreshAt(if (self.state.expiry_deadline_ms) |expiry|
                    if (self.state.admissionFresh() and expiry > now_ms) @min(expiry, retry) else retry
                else
                    retry);
                return;
            }
        }
        if (!self.ports.timer.enabled) return;
        const now_ms = self.ports.timer.now() orelse return;
        if (!self.state.committed or self.state.configuration_apply_state == .applying)
            return;
        const management = if (self.state.management) |*value| value else return;
        const inspection = management.inspect();
        if (inspection.health != .ready or self.state.runtime_uncertain)
            return;
        const desired = management.desiredRegistry() orelse return;
        if (desired.oauth_operation != null) return;
        if (self.refresh_job != null or self.state.refresh_paused) {
            if (self.state.expiry_deadline_ms) |expiry| if (self.state.admissionFresh() and expiry > now_ms)
                self.armRefreshAt(expiry);
            return;
        }
        const recovery_ms = self.nextConnectionRecoveryMs();
        var deadline_ms = if (self.state.refresh_deadline_ms) |deadline|
            @min(deadline, recovery_ms orelse deadline)
        else
            recovery_ms orelse return;
        if (self.state.refresh_not_before_ms) |floor| deadline_ms = @max(floor, deadline_ms);
        if (self.state.expiry_deadline_ms) |expiry| if (self.state.admissionFresh() and expiry > now_ms) {
            deadline_ms = @min(expiry, deadline_ms);
        };
        self.armRefreshAt(@max(now_ms +| 1, deadline_ms));
    }

    pub fn recoverExpiredCatalog(self: *Runtime) bool {
        if (self.shutting_down) return false;
        if (self.state.refresh_paused) {
            policy.blockAdmission(&self.state, .activation_unavailable);
            return true;
        }
        _ = self.queueRefresh(.catalog_blocked, true, false) catch {
            if (self.refresh_job == null and self.state.refresh_pending == null)
                policy.blockAdmissionForCurrentState(&self.state);
        };
        return true;
    }

    pub fn beginShutdown(self: *Runtime) void {
        if (self.shutting_down) return;
        self.shutting_down = true;
        self.reportRefreshStats(true);
        policy.blockAdmission(&self.state, .shutting_down);
        self.replaceActivation(.clear);
        self.state.activation_failed = true;
        self.ports.timer.cancel();
        self.state.refresh_pending = null;
        self.refresh_pending_auto_retry = false;
        self.refresh_pending_cooldown_retry = false;
        self.deferred_retry_task_count = 0;
        self.deferred_retry_ready = false;
        self.clearDroppedRecoveryGenerations();
        if (self.refresh_job) |job| _ = self.ports.executor.cancel(job);
    }

    pub fn finishShutdownAfterExecutorJoin(self: *Runtime) void {
        std.debug.assert(self.shutting_down);
        _ = self.syncRefreshJob();
        std.debug.assert(self.refresh_job == null);
    }
};

fn textSetsEqual(left: []const []const u8, right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left, right) |left_value, right_value|
        if (!std.mem.eql(u8, left_value, right_value)) return false;
    return true;
}

fn writeQuotedField(
    writer: *std.Io.Writer,
    label: []const u8,
    value: []const u8,
) !void {
    try writer.print("{s}: ", .{label});
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
}

fn writeQuotedListItem(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeAll("  ");
    try std.json.Stringify.value(value, .{}, writer);
    try writer.writeByte('\n');
}

const TestHarness = struct {
    queued: ?ports_module.Job = null,
    notifications: usize = 0,
    failed_enqueues: usize = 0,
    armed_deadline_ms: ?u64 = null,
    now_ms: u64 = 100,
    unix_seconds: ?u64 = 1,
    activation_outcome: agent.McpActivationOutcome = .empty,
    activations: usize = 0,
    arm_succeeds: bool = true,

    fn enqueue(
        context: *anyopaque,
        job: ports_module.Job,
    ) error{ ExecutorShuttingDown, QueueFull }!void {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        if (self.failed_enqueues != 0) {
            self.failed_enqueues -= 1;
            return error.QueueFull;
        }
        std.debug.assert(self.queued == null);
        self.queued = job;
    }

    fn cancel(context: *anyopaque, identity: *anyopaque) bool {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        const job = self.queued orelse return false;
        if (job.identity != identity) return false;
        self.queued = null;
        job.cancel_fn(job.context);
        return true;
    }

    fn activate(context: *anyopaque) ports_module.CatalogError!agent.McpActivationOutcome {
        const self: *TestHarness = @ptrCast(@alignCast(context));
        self.activations += 1;
        return self.activation_outcome;
    }

    fn createAdmissionSelection(
        _: *anyopaque,
        _: *const agent.McpActivation,
        _: []const agent.McpServerAllowlist,
    ) ports_module.CatalogError!?*agent.McpSelection {
        return null;
    }

    fn now(context: ?*anyopaque) ?u64 {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        return self.now_ms;
    }

    fn unixNow(context: ?*anyopaque) ?u64 {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        return std.math.mul(u64, self.unix_seconds orelse return null, 1000) catch null;
    }

    fn armAt(context: ?*anyopaque, deadline_ms: u64) bool {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        self.armed_deadline_ms = deadline_ms;
        return self.arm_succeeds;
    }

    fn cancelTimer(context: ?*anyopaque) void {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        self.armed_deadline_ms = null;
    }

    fn notify(context: ?*anyopaque) bool {
        const self: *TestHarness = @ptrCast(@alignCast(context.?));
        self.notifications += 1;
        return true;
    }

    fn ports(self: *TestHarness) ports_module.Ports {
        return .{
            .executor = .{
                .context = self,
                .enqueue_fn = enqueue,
                .cancel_fn = cancel,
            },
            .catalog = .{
                .context = self,
                .activate_fn = activate,
                .create_admission_selection_fn = createAdmissionSelection,
            },
            .timer = .{
                .enabled = true,
                .context = self,
                .now_fn = now,
                .arm_at_fn = armAt,
                .cancel_fn = cancelTimer,
            },
            .notifier = .{
                .context = self,
                .notify_fn = notify,
            },
            .unix_clock = .{ .enabled = true, .context = self, .now_ms_fn = unixNow },
        };
    }

    fn executeQueued(self: *TestHarness) void {
        const job = self.queued.?;
        self.queued = null;
        job.execute_fn(job.context);
    }
};

const OauthTestEffects = struct {
    const StoredSecret = struct { locator: [64]u8 = undefined, locator_len: usize = 0, value: [64]u8 = undefined, value_len: usize = 0 };
    entropy: u8 = 0,
    deleted: usize = 0,
    registry_effect: configuration.PersistenceEffect = .committed,
    created_secrets: [16]StoredSecret = .{StoredSecret{}} ** 16,

    fn fill(raw: ?*anyopaque, output: *[16]u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.entropy += 1;
        @memset(output, self.entropy);
        return true;
    }
    fn journal(_: ?*anyopaque, _: []const u8) configuration.PersistenceEffect {
        return .committed;
    }
    fn registry(raw: ?*anyopaque, _: []const u8) configuration.PersistenceEffect {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return self.registry_effect;
    }
    fn clear(_: ?*anyopaque) configuration.PersistenceEffect {
        return .committed;
    }
    fn probe(_: ?*anyopaque, _: []const u8) configuration.CredentialPresence {
        return .missing;
    }
    fn create(raw: ?*anyopaque, locator: []const u8, secret: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        for (&self.created_secrets) |*entry| if (entry.locator_len == 0) {
            if (locator.len > entry.locator.len or secret.len > entry.value.len) return false;
            @memcpy(entry.locator[0..locator.len], locator);
            @memcpy(entry.value[0..secret.len], secret);
            entry.locator_len = locator.len;
            entry.value_len = secret.len;
            return true;
        };
        return false;
    }
    fn resolve(raw: ?*anyopaque, allocator: std.mem.Allocator, locator: []const u8) configuration.CredentialResolution {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        for (self.created_secrets) |entry| if (std.mem.eql(u8, entry.locator[0..entry.locator_len], locator))
            return .{ .value = allocator.dupe(u8, entry.value[0..entry.value_len]) catch return .out_of_memory };
        return .missing;
    }
    fn delete(raw: ?*anyopaque, _: []const u8) bool {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.deleted += 1;
        return true;
    }

    fn coldRuntime(self: *@This(), harness: *TestHarness, initial_status: []const u8) !Runtime {
        const dynamic = std.mem.eql(u8, initial_status, "client_registration_required");
        var server: configuration.ServerWire = .{
            .id = "oauth",
            .namespace = "oauth",
            .display_name = "OAuth",
            .enabled = true,
            .negotiation = "automatic",
            .timeout_ms = 1000,
            .transport = .{ .kind = "streamable_http", .url = "https://mcp.example.test/mcp" },
            .auth = .{ .kind = "oauth", .oauth = .{
                .status = initial_status,
                .registration = .{ .kind = if (dynamic) "dynamic_registration" else "pre_registered", .issuer = null, .client_id = if (dynamic) null else "client", .token_endpoint_auth_method = if (dynamic) null else "none", .client_credential_revision = if (dynamic) 0 else 1, .client_secret_ref = null },
                .consent = null,
                .grant = null,
            } },
            .connection_approval = null,
            .tools = &.{},
        };
        const approval = configuration.connectionFingerprint(server);
        server.connection_approval = .{ .fingerprint = &approval };
        var servers = [_]configuration.ServerWire{server};
        const initial: configuration.RegistryWire = .{ .schema_version = configuration.schema_version, .generation = 1, .oauth_operation = null, .servers = &servers };
        var buffer: [8192]u8 = undefined;
        return self.restoredRuntime(harness, try configuration.encode(&buffer, initial, test_limits));
    }

    /// A Runtime started from saved registry bytes, as the app starts after
    /// a restart.
    fn restoredRuntime(self: *@This(), harness: *TestHarness, bytes: []const u8) !Runtime {
        const allocator = std.testing.allocator;
        var preparation = try configuration.prepare(allocator, bytes, true, false, .{}, test_limits);
        errdefer preparation.deinit();
        var manifest = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
        errdefer manifest.deinit();
        const management = try configuration.ManagementPort.init(allocator, preparation.registry.?.value, .{
            .persistence = .{ .context = self, .available = true, .commit_journal_fn = journal, .commit_registry_fn = registry, .clear_journal_fn = clear },
            .credentials = .{ .context = self, .available = true, .probe_fn = probe, .create_fn = create, .delete_fn = delete },
            .locator_generator = .{ .context = self, .available = true, .fill_fn = fill },
            .identity_generator = .{ .context = self, .available = true, .fill_fn = fill },
            .limits = test_limits,
            .runtime_manifest = &manifest,
        });
        return Runtime.init(allocator, harness.ports(), .{
            .preparation = preparation,
            .activation = null,
            .activation_failed = false,
            .management = management,
            .admission = .{ .ready = .{ .selection = null, .catalog_generation = null } },
            .host_capabilities = .{ .oauth = true },
            .committed = true,
        });
    }
};

fn testRetainOauthTaskReference(runtime: *Runtime) !void {
    try runtime.state.task_references.ensureUnusedCapacity(std.testing.allocator, 1);
    const reference: state_module.McpTaskReference = reference: {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const tools = try owned.alloc(state_module.McpTaskReference.Tool, 1);
        tools[0] = .{ .server_id = try owned.dupe(u8, "oauth"), .name = try owned.dupe(u8, "echo"), .fingerprint = configuration.runtimeDescriptorFingerprint(runtime.state.management.?.desiredRegistry().?.servers[0]) };
        // A Task with a Run in progress: only that keeps a disabled member.
        break :reference .{ .arena = arena, .task_id = 7, .tools = tools, .in_flight = true };
    };
    runtime.state.task_references.appendAssumeCapacity(reference);
    runtime.updateMemberReferenceCounts();
}

test "ManageMcp list publishes public facts only and repairs only a failed server of the same name" {
    const Text = struct {
        fn contains(_: *const anyopaque, value: []const u8) bool {
            return std.mem.indexOf(u8, value, "known-credential") != null;
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) view.Error!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
    };
    var effects: OauthTestEffects = .{};
    var harness: TestHarness = .{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    const created = try runtime.startInstallation(1, .{ .stdio = .{ .display_name = "Files", .command = "npx", .arguments = &.{"--token=private-argument"}, .auth_mode = .static, .environment_names = &.{ "TOKEN", "OTHER" } } }, .{
        .task_id = 7,
        .run_id = 9,
        .secrets = &.{.{ .name = "TOKEN", .value = "pasted-private-value" }},
    });
    try std.testing.expectEqual(.saved, created.outcome);
    const id = created.server_id.?;
    try std.testing.expectEqual(.saved, try runtime.updateInstallation(2, .{ .server_id = &id, .expected_revision = 1, .phase = .needs_credentials, .active_elapsed_ms = 1 }));
    var context: u8 = 0;
    runtime.publishDirectory(std.testing.io, .{ .context = &context, .contains_sensitive_fn = Text.contains, .write_json_fn = Text.write });
    const capability = runtime.manage_mailbox.input(std.testing.io);
    const listed = capability.list_fn(capability.context, std.testing.allocator).?;
    defer std.testing.allocator.free(listed);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, listed, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(false, parsed.value.object.get("truncated").?.bool);
    const servers = parsed.value.object.get("servers").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), servers.len);
    try std.testing.expectEqualStrings("https://mcp.example.test", servers[0].object.get("origin").?.string);
    const files = servers[1].object;
    try std.testing.expectEqualStrings("Files", files.get("name").?.string);
    try std.testing.expectEqualStrings("npx", files.get("command").?.string);
    try std.testing.expectEqualStrings("needs_credentials", files.get("install").?.object.get("phase").?.string);
    const missing = files.get("install").?.object.get("missing").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), missing.len);
    try std.testing.expectEqualStrings("OTHER", missing[0].string);
    for ([_][]const u8{ "private-argument", "pasted-private-value", "example.test/mcp" }) |hidden|
        try std.testing.expect(std.mem.indexOf(u8, listed, hidden) == null);
    // An installation under way is busy; once failed, the same transport repairs it.
    const add: @import("metawork_agent_contract").mcp_manage.Add = .{ .name = "Files", .transport = .{ .stdio = .{ .command = "npx", .args = &.{}, .env = &.{} } } };
    try std.testing.expectEqual(agent.mcp_manage.Refusal.busy, runtime.installationTarget(add).refused);
    try std.testing.expectEqual(.saved, try runtime.updateInstallation(3, .{ .server_id = &id, .expected_revision = 2, .phase = .failed, .failure = .connection_failed, .active_elapsed_ms = 1 }));
    try std.testing.expectEqualSlices(u8, &id, &runtime.installationTarget(add).repair);
    const as_http: @import("metawork_agent_contract").mcp_manage.Add = .{ .name = "Files", .transport = .{ .http = .{ .url = "https://a.test", .headers = &.{}, .oauth = false } } };
    try std.testing.expectEqual(agent.mcp_manage.Refusal.exists, runtime.installationTarget(as_http).refused);
    const oauth_name: @import("metawork_agent_contract").mcp_manage.Add = .{ .name = "OAuth", .transport = .{ .http = .{ .url = "https://a.test", .headers = &.{}, .oauth = false } } };
    try std.testing.expectEqual(agent.mcp_manage.Refusal.exists, runtime.installationTarget(oauth_name).refused);
}

test "an ended installation the user enabled with a tool leaves the cards and is not repaired, also after a restart" {
    const Check = struct {
        const Add = union(enum) { busy, exists, repair: [configuration.created_identity_bytes]u8 };

        fn contains(_: *const anyopaque, _: []const u8) bool {
            return false;
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) view.Error!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
        fn text(context: *const u8) TextProjection {
            return .{ .context = context, .contains_sensitive_fn = contains, .write_json_fn = write };
        }
        fn generation(runtime: *Runtime) u64 {
            return runtime.state.management.?.desiredRegistry().?.generation;
        }
        fn revision(runtime: *Runtime, id: []const u8) u64 {
            return state_module.findMcpServer(runtime.state.management.?.desiredRegistry().?.servers, id).?.installation.?.revision;
        }
        /// Whether the Host still gives the installation of `id` to the
        /// cards on the connectors page and in its source Task.
        fn shown(runtime: *Runtime, id: []const u8) !bool {
            const context: u8 = 0;
            var buffer: [16 * 1024]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            try runtime.writeInstallation(&writer, text(&context));
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
            defer parsed.deinit();
            for (parsed.value.object.get("operations").?.array.items) |operation| {
                if (std.mem.eql(u8, operation.object.get("serverId").?.string, id)) return true;
            }
            return false;
        }
        /// What a ManageMcp add of `name` comes to, on the directory the
        /// Run's callback checks and again on main; the two agree.
        fn add(runtime: *Runtime, name: []const u8) !Add {
            const context: u8 = 0;
            runtime.publishDirectory(std.testing.io, text(&context));
            const checked = manage.addTarget(runtime.manage_mailbox.directory.entries, name, .stdio);
            const request: agent.mcp_manage.Add = .{ .name = name, .transport = .{ .stdio = .{ .command = "node", .args = &.{}, .env = &.{} } } };
            switch (runtime.installationTarget(request)) {
                .new => return error.TestUnexpectedResult,
                .repair => |id| {
                    try std.testing.expect(checked == .repair);
                    return .{ .repair = id };
                },
                .refused => |refusal| {
                    try std.testing.expect(checked == .refused);
                    try std.testing.expectEqual(refusal, checked.refused);
                    return switch (refusal) {
                        .busy => .busy,
                        .exists => .exists,
                        else => error.TestUnexpectedResult,
                    };
                },
            }
        }
        fn enable(runtime: *Runtime, id: []const u8, enabled: bool) !void {
            try std.testing.expectEqual(.saved, try runtime.setServerEnabled(generation(runtime), .{ .server_id = id, .enabled = enabled }));
        }
        fn allow(runtime: *Runtime, id: []const u8) !void {
            try std.testing.expectEqual(.saved, try runtime.setAllowedTools(generation(runtime), .{ .server_id = id, .tools = &.{"echo"} }));
        }
        fn advance(runtime: *Runtime, id: []const u8, phase: configuration.InstallationPhase, initial_tools: ?[]const []const u8) !void {
            try std.testing.expectEqual(.saved, try runtime.updateInstallation(generation(runtime), .{
                .server_id = id,
                .expected_revision = revision(runtime, id),
                .phase = phase,
                .failure = if (phase == .failed) .connection_failed else null,
                .active_elapsed_ms = 1,
                .initial_tools = initial_tools,
            }));
        }
        fn start(runtime: *Runtime, name: []const u8, existing: ?[]const u8) ![configuration.created_identity_bytes]u8 {
            const created = try runtime.startInstallation(generation(runtime), .{ .stdio = .{ .display_name = name, .command = "node" } }, .{ .task_id = 7, .run_id = 9, .existing_server_id = existing });
            try std.testing.expectEqual(.saved, created.outcome);
            return created.server_id.?;
        }
        /// Shows its card and an add of its name repairs it.
        fn repairable(runtime: *Runtime, name: []const u8, id: []const u8) !void {
            try std.testing.expect(try shown(runtime, id));
            try std.testing.expectEqualSlices(u8, id, &(try add(runtime, name)).repair);
        }
        /// No card, and an add of its name is refused as an existing server.
        fn takenOver(runtime: *Runtime, name: []const u8, id: []const u8) !void {
            try std.testing.expect(!try shown(runtime, id));
            try std.testing.expectEqual(Add.exists, try add(runtime, name));
        }
    };
    var effects: OauthTestEffects = .{};
    var harness: TestHarness = .{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();

    // Failed, then a tool allowed while disabled: still repairable.
    const failed = try Check.start(&runtime, "Failed", null);
    try Check.advance(&runtime, &failed, .connecting, null);
    try std.testing.expect(try Check.shown(&runtime, &failed));
    try std.testing.expectEqual(Check.Add.busy, try Check.add(&runtime, "Failed"));
    try Check.advance(&runtime, &failed, .failed, null);
    try Check.repairable(&runtime, "Failed", &failed);
    try Check.allow(&runtime, &failed);
    try Check.repairable(&runtime, "Failed", &failed);
    // A repair under way is unchanged while the server is enabled with a tool.
    _ = try Check.start(&runtime, "Failed", &failed);
    try Check.advance(&runtime, &failed, .connecting, null);
    const connecting = state_module.findMcpServer(runtime.state.management.?.desiredRegistry().?.servers, &failed).?;
    try std.testing.expect(configuration.serverEnabled(connecting) and connecting.tools.len == 1);
    try std.testing.expect(try Check.shown(&runtime, &failed));
    try std.testing.expectEqual(Check.Add.busy, try Check.add(&runtime, "Failed"));
    // Failed again, then enabled by hand with its tool: taken over.
    try Check.advance(&runtime, &failed, .failed, null);
    try Check.repairable(&runtime, "Failed", &failed);
    try Check.enable(&runtime, &failed, true);
    try Check.takenOver(&runtime, "Failed", &failed);

    // No tools: enabled without a tool stays repairable until a tool is allowed.
    const empty = try Check.start(&runtime, "Empty", null);
    try Check.advance(&runtime, &empty, .connecting, null);
    try Check.advance(&runtime, &empty, .no_tools, &.{});
    try Check.repairable(&runtime, "Empty", &empty);
    try Check.allow(&runtime, &empty);
    try Check.takenOver(&runtime, "Empty", &empty);

    // Stopped: enabled by hand without a tool, then with one.
    const stopped = try Check.start(&runtime, "Stopped", null);
    try std.testing.expectEqual(.saved, try runtime.cancelInstallation(&stopped, Check.revision(&runtime, &stopped)));
    try Check.repairable(&runtime, "Stopped", &stopped);
    try Check.enable(&runtime, &stopped, true);
    try Check.repairable(&runtime, "Stopped", &stopped);
    try Check.allow(&runtime, &stopped);
    try Check.takenOver(&runtime, "Stopped", &stopped);

    // Disabled again: the record is current again.
    try Check.enable(&runtime, &empty, false);
    try Check.repairable(&runtime, "Empty", &empty);

    // After a restart the saved records read the same way.
    var buffer: [configuration.max_store_bytes]u8 = undefined;
    const bytes = try configuration.encode(&buffer, runtime.state.management.?.desiredRegistry().?, test_limits);
    var restarted_harness: TestHarness = .{};
    var restarted = try effects.restoredRuntime(&restarted_harness, bytes);
    defer restarted.deinit();
    try Check.takenOver(&restarted, "Failed", &failed);
    try Check.takenOver(&restarted, "Stopped", &stopped);
    try Check.repairable(&restarted, "Empty", &empty);
    // The history is kept as it was.
    for ([_][]const u8{ &failed, &empty, &stopped }, [_]configuration.InstallationPhase{ .failed, .no_tools, .cancelled }) |id, phase|
        try std.testing.expectEqual(phase, state_module.findMcpServer(restarted.state.management.?.desiredRegistry().?.servers, id).?.installation.?.phase);
}

test "installation Stop persists a veto during apply without waiting for the apply worker" {
    var effects: OauthTestEffects = .{};
    var harness: TestHarness = .{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    const created = try runtime.startInstallation(1, .{ .stdio = .{ .display_name = "Install", .command = "node" } }, .{
        .task_id = 7,
        .run_id = 9,
    });
    try std.testing.expectEqual(.saved, created.outcome);
    const id = created.server_id.?;
    try std.testing.expectEqual(.saved, try runtime.updateInstallation(2, .{ .server_id = &id, .expected_revision = 1, .phase = .connecting, .active_elapsed_ms = 1 }));
    runtime.state.configuration_apply_state = .applying;
    defer runtime.state.configuration_apply_state = .idle;
    try std.testing.expectEqual(.rejected, try runtime.finishInstallation(&id, 2, 2));
    try std.testing.expectEqual(.saved, try runtime.cancelInstallation(&id, 2));
    const registry = runtime.state.management.?.desiredRegistry().?;
    try std.testing.expectEqual(@as(u64, 3), registry.generation);
    const cancelled = state_module.findMcpServer(registry.servers, &id).?;
    try std.testing.expectEqual(.cancelled, cancelled.installation.?.phase);
    try std.testing.expect(!configuration.serverEnabled(cancelled));
    try std.testing.expect(!cancelled.installation.?.initial_grant_pending);
    try std.testing.expect(!runtime.installationReady(&id));
    try std.testing.expectEqual(@as(usize, 0), harness.activations);
    var buffer: [configuration.max_store_bytes]u8 = undefined;
    var preparation = try configuration.prepare(std.testing.allocator, try configuration.encode(&buffer, registry, test_limits), true, false, .{}, test_limits);
    defer preparation.deinit();
    try std.testing.expectEqual(.disabled, std.meta.activeTag(preparation.server_states[1]));
}

test "private OAuth endpoints keep resource bytes out of durable consent including dynamic registration" {
    for ([_]bool{ false, true }) |dynamic| {
        var effects: OauthTestEffects = .{};
        var harness: TestHarness = .{};
        var runtime = try effects.coldRuntime(&harness, if (dynamic) "client_registration_required" else "consent_required");
        defer runtime.deinit();
        const private_url = "https://mcp.example.test/k/synthetic?route=private";
        try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(1, .{
            .server_id = "oauth",
            .display_name = "Private OAuth",
            .negotiation = "automatic",
            .timeout_ms = 1000,
            .url = private_url,
            .sensitive_endpoint = true,
            .client = if (dynamic) .dynamic_registration else .{ .pre_registered = .{ .client_id = "client" } },
        }));
        var start = (try runtime.beginAuthorization(2, "oauth", "private-attempt")).?;
        defer start.deinit();
        try std.testing.expectEqualStrings("https://mcp.example.test", start.endpoint);
        try std.testing.expect(start.private_endpoint != null);
        try std.testing.expect(runtime.advanceAuthorization("private-attempt", .awaiting_consent));
        const resource_copy = try std.testing.allocator.dupe(u8, private_url);
        defer std.testing.allocator.free(resource_copy);
        const captured = try runtime.captureOauthResource(2, .{ .server_id = "oauth", .resource = resource_copy });
        try std.testing.expectEqual(.saved, captured.outcome);
        const resource_identity = captured.identity.?;
        if (dynamic) {
            const operation = (try runtime.beginOauthDynamicRegistration(.{
                .server_id = "oauth",
                .resource = private_url,
                .private_resource_identity = &resource_identity,
                .issuer = "https://issuer.example.test",
                .scopes = &.{"read"},
                .redirect_uri = "http://127.0.0.1/callback",
            })).started;
            try std.testing.expect(runtime.advanceAuthorization("private-attempt", .registering));
            try std.testing.expectEqual(.saved, try runtime.completeOauthDynamicRegistration(.{
                .operation_id = operation.id,
                .server_id = "oauth",
                .client_id = "issued-client",
                .token_endpoint_auth_method = "none",
            }));
        }
        const authorized = try runtime.authorizeOauth(.{
            .attempt_id = 1,
            .server_id = "oauth",
            .resource = private_url,
            .private_resource_identity = &resource_identity,
            .issuer = "https://issuer.example.test",
            .scopes = &.{"read"},
            .redirect_uri = "http://127.0.0.1/callback",
        });
        try std.testing.expect(authorized == .ready);
        try std.testing.expectEqualStrings("https://mcp.example.test", authorized.ready.resource);
        const private_resource = authorized.ready.private_resource.?;
        const resolved = try configuration.resolvePrivateEndpoint(std.testing.allocator, private_resource, .{ .context = &effects, .available = true, .resolve_fn = OauthTestEffects.resolve }, test_limits);
        defer {
            std.crypto.secureZero(u8, resolved);
            std.testing.allocator.free(resolved);
        }
        try std.testing.expectEqualStrings(private_url, resolved);
        var encoded: [configuration.max_store_bytes]u8 = undefined;
        const bytes = try configuration.encode(&encoded, runtime.state.management.?.desiredRegistry().?, test_limits);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "synthetic") == null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "route=private") == null);
        try std.testing.expect(runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.pending_resource == null);
        try std.testing.expect(runtime.advanceAuthorization("private-attempt", .awaiting_browser));
        const exchange = (try runtime.beginOauthCodeExchange("oauth")).started;
        try std.testing.expectEqualStrings(&resource_identity, exchange.private_resource.?.identity);
    }
}

fn testGrantedOauthRuntime(effects: *OauthTestEffects, harness: *TestHarness, refreshable: bool, expiry: ?u64) !Runtime {
    var runtime = try effects.coldRuntime(harness, "consent_required");
    errdefer runtime.deinit();
    var start = (try runtime.beginAuthorization(1, "oauth", "attempt")).?;
    defer start.deinit();
    try std.testing.expect(runtime.advanceAuthorization("attempt", .awaiting_consent));
    try std.testing.expect((try runtime.authorizeOauth(.{ .attempt_id = 1, .server_id = "oauth", .resource = "https://mcp.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{"files.read"}, .redirect_uri = "http://127.0.0.1:43123/auth/callback" })) == .ready);
    try std.testing.expect(runtime.advanceAuthorization("attempt", .awaiting_browser));
    const exchange = (try runtime.beginOauthCodeExchange("oauth")).started;
    try std.testing.expect(runtime.advanceAuthorization("attempt", .exchanging));
    var access = "access-token".*;
    var refresh = "refresh-token".*;
    try std.testing.expectEqual(.saved, try runtime.completeOauthCodeExchange(.{ .operation_id = exchange.operation.id, .server_id = "oauth", .access_token = &access, .refresh_token = if (refreshable) &refresh else null, .expires_at_unix_ms = expiry }));
    try std.testing.expect(runtime.finishAuthorization("attempt", null));
    return runtime;
}

fn testMcpProjection(runtime: *const Runtime, bytes: []u8) ![]const u8 {
    const Text = struct {
        fn contains(_: *const anyopaque, _: []const u8) bool {
            return false;
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) view.Error!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
    };
    var writer = std.Io.Writer.fixed(bytes);
    try writeProjection(runtime, &writer, .{ .context = runtime, .contains_sensitive_fn = Text.contains, .write_json_fn = Text.write });
    return writer.buffered();
}

fn testOauthRecoveryProjection(runtime: *const Runtime, fixture_name: []const u8) !void {
    var bytes: [32 * 1024]u8 = undefined;
    const projection = try testMcpProjection(runtime, &bytes);
    try std.testing.expect(std.mem.indexOf(u8, projection, "new-access-token") == null);
    const actual = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, projection, .{});
    defer actual.deinit();
    const expected = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, @embedFile("testdata/oauth-recovery-view.json"), .{});
    defer expected.deinit();
    const server = actual.value.object.get("servers").?.array.items[0].object;
    var fields = expected.value.object.get(fixture_name).?.object.iterator();
    while (fields.next()) |field| {
        const value = server.get(field.key_ptr.*).?;
        switch (field.value_ptr.*) {
            .string => |wanted| try std.testing.expectEqualStrings(wanted, value.string),
            .bool => |wanted| try std.testing.expectEqual(wanted, value.bool),
            else => unreachable,
        }
    }
}

fn testAuthorizationFailureProjection(runtime: *const Runtime, bytes: []u8) !std.json.Parsed(std.json.Value) {
    // Text containing "secret" stands for a known credential.
    const Text = struct {
        fn contains(_: *const anyopaque, value: []const u8) bool {
            return std.mem.indexOf(u8, value, "secret") != null;
        }
        fn write(_: *const anyopaque, writer: *std.Io.Writer, value: []const u8) view.Error!void {
            std.json.Stringify.value(value, .{}, writer) catch return error.SnapshotTooLarge;
        }
    };
    var writer = std.Io.Writer.fixed(bytes);
    try writeProjection(runtime, &writer, .{ .context = runtime, .contains_sensitive_fn = Text.contains, .write_json_fn = Text.write });
    return std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
}

test "Product MCP projects a server's authorization failure until that server is authorized again" {
    var effects: OauthTestEffects = .{};
    var harness: TestHarness = .{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    var bytes: [32 * 1024]u8 = undefined;

    var first = (try runtime.beginAuthorization(1, "oauth", "first")).?;
    first.deinit();
    try std.testing.expect(runtime.finishAuthorization("first", .{
        .step = .token_exchange,
        .reason = .oauth_error,
        .http_status = 400,
        .error_code = "invalid_grant",
        .description = "Authorization code expired",
    }));
    {
        const parsed = try testAuthorizationFailureProjection(&runtime, &bytes);
        defer parsed.deinit();
        const failure = parsed.value.object.get("servers").?.array.items[0].object.get("authorizationFailure").?.object;
        try std.testing.expectEqualStrings("token_exchange", failure.get("step").?.string);
        try std.testing.expectEqualStrings("oauth_error", failure.get("reason").?.string);
        try std.testing.expectEqual(@as(i64, 400), failure.get("httpStatus").?.integer);
        try std.testing.expectEqualStrings("invalid_grant", failure.get("error").?.string);
        try std.testing.expectEqualStrings("Authorization code expired", failure.get("errorDescription").?.string);
    }

    // Starting again clears the old failure; out-of-bound values and text
    // naming a known credential are withheld whole.
    var second = (try runtime.beginAuthorization(1, "oauth", "second")).?;
    second.deinit();
    try std.testing.expectEqual(@as(usize, 0), runtime.state.authorization_failures.items.len);
    try std.testing.expect(runtime.finishAuthorization("second", .{
        .step = .authorization,
        .reason = .oauth_error,
        .http_status = 9999,
        .error_code = "access_denied",
        .description = "Denied for secret-value",
    }));
    {
        const parsed = try testAuthorizationFailureProjection(&runtime, &bytes);
        defer parsed.deinit();
        const failure = parsed.value.object.get("servers").?.array.items[0].object.get("authorizationFailure").?.object;
        try std.testing.expectEqualStrings("authorization", failure.get("step").?.string);
        try std.testing.expect(failure.get("httpStatus").? == .null);
        try std.testing.expectEqualStrings("access_denied", failure.get("error").?.string);
        try std.testing.expect(failure.get("errorDescription").? == .null);
    }
    try std.testing.expect(runtime.finishAuthorization("second", null) == false);

    // A finish without a failure (success or user cancellation) leaves none.
    var third = (try runtime.beginAuthorization(1, "oauth", "third")).?;
    third.deinit();
    try std.testing.expect(runtime.finishAuthorization("third", null));
    {
        const parsed = try testAuthorizationFailureProjection(&runtime, &bytes);
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("servers").?.array.items[0].object.get("authorizationFailure").? == .null);
    }
}

test "Product MCP expired cold grant waits without changing membership and resumes with new credentials" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try testGrantedOauthRuntime(&effects, &harness, true, 90_000);
    defer runtime.deinit();
    try testOauthRecoveryProjection(&runtime, "untried");
    harness.unix_seconds = 100;
    try std.testing.expect((try runtime.prepareConfigurationStep(3, .automatic)) == null);
    try std.testing.expectEqual(.current, runtime.state.management.?.inspect().runtime_alignment);
    try std.testing.expectEqual(.idle, runtime.state.configuration_apply_state);
    try std.testing.expectEqual(.waiting_auth, runtime.state.management.?.convergence.results.items[0].outcome);
    try std.testing.expect(runtime.inspectDesiredConfiguration().?.authorization_recovery_pending);
    try testOauthRecoveryProjection(&runtime, "waiting");
    var binding = (try runtime.beginOauthRefresh("oauth")).started;
    defer binding.deinit();
    try std.testing.expectEqual(.absent, binding.runtime_binding);
    try testOauthRecoveryProjection(&runtime, "refreshing");
    var new_access = "new-access-token".*;
    const Commit = struct {
        called: bool = false,
        fn commit(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.called = true;
        }
    };
    var commit = Commit{};
    try std.testing.expectEqual(.saved, try runtime.completeOauthRefresh(.{ .operation_id = binding.operation_id, .server_id = "oauth", .access_token = &new_access, .expires_at_unix_ms = 999_000 }, .{ .context = &commit, .commit_fn = Commit.commit }));
    try std.testing.expect(commit.called);
    var step = (try runtime.prepareConfigurationStep(4, .automatic)).?;
    defer step.deinit();
    try std.testing.expectEqual(.add, step.target.kind);
    const desired = runtime.state.management.?.desiredRegistry().?;
    var buffer: [8192]u8 = undefined;
    var prepared = try configuration.prepare(std.testing.allocator, try configuration.encode(&buffer, desired, test_limits), true, false, .{ .context = &effects, .available = true, .resolve_fn = OauthTestEffects.resolve }, test_limits);
    defer prepared.deinit();
    try std.testing.expectEqual(.eligible, prepared.server_states[0]);
    var found = false;
    for (prepared.credentials) |credential| if (std.mem.eql(u8, credential.locator, desired.servers[0].auth.oauth.?.grant.?.access_token_ref)) {
        try std.testing.expectEqualStrings("new-access-token", credential.secret);
        found = true;
    };
    try std.testing.expect(found);
}

test "Product MCP expired grant without refresh token schedules reauthorization without an apply loop" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try testGrantedOauthRuntime(&effects, &harness, false, 90_000);
    defer runtime.deinit();
    harness.unix_seconds = 100;
    const expiry = runtime.nextOauthExpiry().?;
    try std.testing.expect(!expiry.refresh);
    try std.testing.expectEqual(@as(u64, 90_000), expiry.expires_at_unix_ms);
    try std.testing.expect((try runtime.prepareConfigurationStep(3, .automatic)) == null);
    try std.testing.expectEqual(.applied, try runtime.requireOauthReauthorization(.{ .server_id = expiry.server_id, .source_fingerprint = expiry.source_fingerprint, .reason = .expired_grant, .consent_epoch = expiry.consent_epoch, .token_revision = expiry.token_revision, .challenge_scopes = &.{}, .challenge_scopes_complete = false }));
    try std.testing.expectEqualStrings("reauth_required", runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.status);
    try std.testing.expect(runtime.nextOauthExpiry() == null);
    try std.testing.expect((try runtime.prepareConfigurationStep(4, .automatic)) == null);
    try std.testing.expect(runtime.canBeginAuthorization(4, "oauth"));
}

test "Product MCP token expiry never becomes a loaded member removal" {
    for ([_]bool{ false, true }) |refreshable| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try testGrantedOauthRuntime(&effects, &harness, refreshable, 90_000);
        defer runtime.deinit();
        var step = (try runtime.prepareConfigurationStep(3, .automatic)).?;
        defer step.deinit();
        var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &step.preparation)).?;
        try std.testing.expect(runtime.completeConfigurationApply(3, &step.preparation, &manifest, null, null, false));
        step.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
        harness.unix_seconds = 100;
        try std.testing.expect((try runtime.prepareConfigurationStep(3, .automatic)) == null);
        try std.testing.expect(runtime.state.management.?.runtime_manifest.?.entries[0].state == .loaded);
        if (refreshable) try std.testing.expect(runtime.nextOauthExpiry().?.runtime_loaded) else try std.testing.expect(runtime.nextOauthExpiry() == null);
        const oauth = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
        try std.testing.expectEqualStrings("ready", oauth.status);
        try std.testing.expect(oauth.grant != null);
        try std.testing.expectEqual(.current, runtime.state.management.?.inspect().runtime_alignment);
    }
}

test "disabled retained OAuth auth refusal is terminal and does not prevent final removal" {
    for ([_]bool{ false, true }) |refreshable| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try testGrantedOauthRuntime(&effects, &harness, refreshable, 90_000);
        defer runtime.deinit();
        var step = (try runtime.prepareConfigurationStep(3, .automatic)).?;
        defer step.deinit();
        var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &step.preparation)).?;
        try std.testing.expect(runtime.completeConfigurationApply(3, &step.preparation, &manifest, null, null, false));
        step.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
        const source = configuration.runtimeDescriptorFingerprint(runtime.state.management.?.desiredRegistry().?.servers[0]);
        try runtime.state.task_references.ensureUnusedCapacity(std.testing.allocator, 1);
        const reference: state_module.McpTaskReference = reference: {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            errdefer arena.deinit();
            const owned = arena.allocator();
            const tools = try owned.alloc(state_module.McpTaskReference.Tool, 1);
            tools[0] = .{ .server_id = try owned.dupe(u8, "oauth"), .name = try owned.dupe(u8, "echo"), .fingerprint = source };
            // A Task with a Run in progress: only that keeps a disabled member.
            break :reference .{ .arena = arena, .task_id = 7, .tools = tools, .in_flight = true };
        };
        runtime.state.task_references.appendAssumeCapacity(reference);
        runtime.updateMemberReferenceCounts();
        try std.testing.expectEqual(.saved, try runtime.setServerEnabled(3, .{ .server_id = "oauth", .enabled = false }));
        try std.testing.expectEqual(@as(u32, 1), runtime.state.management.?.runtime_manifest.?.entries[0].task_references);
        for (0..3) |_| try std.testing.expectEqual(.stale, try runtime.requireOauthReauthorization(.{ .server_id = "oauth", .source_fingerprint = source, .reason = .challenge, .consent_epoch = 1, .token_revision = 1, .challenge_scopes = &.{}, .challenge_scopes_complete = false }));
        const oauth = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
        try std.testing.expectEqualStrings("ready", oauth.status);
        try std.testing.expect(oauth.grant != null);
        try std.testing.expect((try runtime.prepareConfigurationStep(4, .automatic)) == null);
        runtime.releaseTaskReference(7);
        var removal = (try runtime.prepareConfigurationStep(4, .automatic)).?;
        defer removal.deinit();
        try std.testing.expectEqual(.remove, removal.target.kind);
    }
}

test "only a Task with a Run in progress keeps a disabled member and its OAuth renewal" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try testGrantedOauthRuntime(&effects, &harness, true, 90_000);
    defer runtime.deinit();
    var step = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer step.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &step.preparation)).?;
    try std.testing.expect(runtime.completeConfigurationApply(3, &step.preparation, &manifest, null, null, false));
    step.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
    try testRetainOauthTaskReference(&runtime);
    try std.testing.expectEqual(.saved, try runtime.setServerEnabled(3, .{ .server_id = "oauth", .enabled = false }));
    const server = runtime.state.management.?.desiredRegistry().?.servers[0];
    try std.testing.expectEqual(@as(u32, 1), runtime.state.management.?.runtime_manifest.?.entries[0].task_references);
    try std.testing.expect(policy.runtimeOauthRefreshEligible(&runtime.state, server));

    const Probe = struct {
        fn idle(_: *const anyopaque, _: u64) bool {
            return false;
        }
    };
    // The Run ended: the Task's next Run replaces its selection, so nothing
    // holds the disabled member or renews its grant.
    try std.testing.expect(runtime.syncTaskRuns(.{ .context = &harness, .running_fn = Probe.idle }));
    try std.testing.expectEqual(@as(u32, 0), runtime.state.management.?.runtime_manifest.?.entries[0].task_references);
    try std.testing.expect(!policy.runtimeOauthRefreshEligible(&runtime.state, server));
    try std.testing.expect(!runtime.syncTaskRuns(.{ .context = &harness, .running_fn = Probe.idle }));
    // A starting Run claims the member before any lifecycle sync sees it.
    runtime.markTaskRunStarting(7);
    try std.testing.expectEqual(@as(u32, 1), runtime.state.management.?.runtime_manifest.?.entries[0].task_references);
    // A replacement with no MCP tool leaves the Task nothing to hold.
    runtime.installTaskReference(7, null);
    try std.testing.expectEqual(@as(u32, 0), runtime.state.management.?.runtime_manifest.?.entries[0].task_references);
    try std.testing.expectEqual(@as(usize, 0), runtime.state.task_references.items.len);
}

test "expired nonrefreshable replacement fails with login available and preserves the loaded member" {
    for ([_]bool{ false, true }) |referenced| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try testGrantedOauthRuntime(&effects, &harness, false, 90_000);
        defer runtime.deinit();
        var original = (try runtime.prepareConfigurationStep(3, .automatic)).?;
        defer original.deinit();
        var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &original.preparation)).?;
        try std.testing.expect(runtime.completeConfigurationApply(3, &original.preparation, &manifest, null, null, false));
        original.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
        if (referenced) try testRetainOauthTaskReference(&runtime);
        const current = runtime.state.management.?.desiredRegistry().?.servers[0];
        const loaded_source = configuration.runtimeDescriptorFingerprint(current);
        try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(3, .{ .server_id = "oauth", .display_name = "OAuth", .negotiation = current.negotiation, .timeout_ms = current.timeout_ms + 1, .url = "https://mcp.example.test/mcp", .client = .{ .pre_registered = .{ .client_id = current.auth.oauth.?.registration.client_id.?, .token_endpoint_auth_method = "none" } } }));
        harness.unix_seconds = 100;
        const retired_before = effects.deleted;
        try std.testing.expect((try runtime.prepareConfigurationStep(4, .automatic)) == null);
        try std.testing.expectEqual(.failed, runtime.state.management.?.convergence.results.items[0].outcome);
        try std.testing.expect(!runtime.inspectDesiredConfiguration().?.authorization_recovery_pending);
        try std.testing.expect(runtime.nextOauthExpiry() == null);
        try std.testing.expect(runtime.canBeginAuthorization(4, "oauth"));
        try testOauthRecoveryProjection(&runtime, "blocked_replacement");
        for (0..3) |_| try std.testing.expect((try runtime.prepareConfigurationStep(4, .automatic)) == null);
        try std.testing.expect((try runtime.prepareConfigurationStep(4, .{ .retry_server = "oauth" })) == null);
        try std.testing.expect(runtime.canBeginAuthorization(4, "oauth"));
        const oauth = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
        try std.testing.expectEqualStrings("ready", oauth.status);
        try std.testing.expect(oauth.grant != null);
        try std.testing.expectEqual(retired_before, effects.deleted);
        const actual = runtime.state.management.?.runtime_manifest.?.entries[0];
        try std.testing.expect(actual.state == .loaded);
        try std.testing.expectEqualSlices(u8, &loaded_source, &actual.state.loaded);
        try std.testing.expectEqual(@as(u32, if (referenced) 1 else 0), actual.task_references);
    }
}

test "OAuth refresh protects a loaded id across rejected timeout replacement and rollback" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try testGrantedOauthRuntime(&effects, &harness, true, 90_000);
    defer runtime.deinit();
    var original = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer original.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &original.preparation)).?;
    try std.testing.expect(runtime.completeConfigurationApply(3, &original.preparation, &manifest, null, null, false));
    original.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
    const current = runtime.state.management.?.desiredRegistry().?.servers[0];
    const original_timeout = current.timeout_ms;
    try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(3, .{ .server_id = "oauth", .display_name = "OAuth", .negotiation = current.negotiation, .timeout_ms = original_timeout + 1, .url = "https://mcp.example.test/mcp", .client = .{ .pre_registered = .{ .client_id = current.auth.oauth.?.registration.client_id.?, .token_endpoint_auth_method = "none" } } }));
    try std.testing.expect(!policy.runtimeOauthLoaded(&runtime.state, runtime.state.management.?.desiredRegistry().?.servers[0]));
    const Commit = struct {
        count: usize = 0,
        fn commit(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
        }
    };
    var commit = Commit{};
    var first = (try runtime.beginOauthRefresh("oauth")).started;
    defer first.deinit();
    try std.testing.expectEqual(.retained_descriptor, first.runtime_binding);
    var access = "new-access-token".*;
    try std.testing.expectEqual(.saved, try runtime.completeOauthRefresh(.{ .operation_id = first.operation_id, .server_id = "oauth", .access_token = &access, .expires_at_unix_ms = 999_000 }, .{ .context = &commit, .commit_fn = Commit.commit }));
    var replacement = (try runtime.prepareConfigurationStep(5, .automatic)).?;
    defer replacement.deinit();
    try std.testing.expectEqual(.replace, replacement.target.kind);
    try std.testing.expect(runtime.failConfigurationApply(5, .rejected));
    const changed = runtime.state.management.?.desiredRegistry().?.servers[0];
    try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(5, .{ .server_id = "oauth", .display_name = "OAuth", .negotiation = changed.negotiation, .timeout_ms = original_timeout, .url = "https://mcp.example.test/mcp", .client = .{ .pre_registered = .{ .client_id = changed.auth.oauth.?.registration.client_id.?, .token_endpoint_auth_method = "none" } } }));
    var second = (try runtime.beginOauthRefresh("oauth")).started;
    defer second.deinit();
    try std.testing.expectEqual(.matching_descriptor, second.runtime_binding);
    try std.testing.expectEqual(@as(u64, 2), second.token_revision);
    var next = "next-access-token".*;
    try std.testing.expectEqual(.saved, try runtime.completeOauthRefresh(.{ .operation_id = second.operation_id, .server_id = "oauth", .access_token = &next, .expires_at_unix_ms = 1_999_000 }, .{ .context = &commit, .commit_fn = Commit.commit }));
    try std.testing.expectEqual(@as(usize, 2), commit.count);
    try std.testing.expectEqualStrings("ready", runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.status);
}

test "refresh of a new consent retains the referenced old descriptor and retries replacement" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try testGrantedOauthRuntime(&effects, &harness, true, 90_000);
    defer runtime.deinit();
    var initial = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer initial.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &initial.preparation)).?;
    try std.testing.expect(runtime.completeConfigurationApply(3, &initial.preparation, &manifest, null, null, false));
    initial.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
    try testRetainOauthTaskReference(&runtime);
    const current = runtime.state.management.?.desiredRegistry().?.servers[0];
    const original_source = configuration.runtimeDescriptorFingerprint(current);
    try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(3, .{ .server_id = "oauth", .display_name = "OAuth", .negotiation = current.negotiation, .timeout_ms = current.timeout_ms + 1, .url = "https://mcp.example.test/mcp", .client = .{ .pre_registered = .{ .client_id = current.auth.oauth.?.registration.client_id.?, .token_endpoint_auth_method = "none" } } }));
    var first = (try runtime.prepareConfigurationStep(4, .automatic)).?;
    defer first.deinit();
    try std.testing.expect(runtime.failConfigurationApply(4, .rejected));
    var relogin = (try runtime.beginAuthorization(4, "oauth", "relogin")).?;
    defer relogin.deinit();
    try std.testing.expect(runtime.advanceAuthorization("relogin", .awaiting_consent));
    try std.testing.expect((try runtime.authorizeOauth(.{ .attempt_id = 2, .server_id = "oauth", .resource = "https://mcp.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{"files.read"}, .redirect_uri = "http://127.0.0.1:43123/auth/callback" })) == .ready);
    try std.testing.expect(runtime.advanceAuthorization("relogin", .awaiting_browser));
    const exchange = (try runtime.beginOauthCodeExchange("oauth")).started;
    try std.testing.expect(runtime.advanceAuthorization("relogin", .exchanging));
    var access = "consent-2-access".*;
    var refresh = "consent-2-refresh".*;
    try std.testing.expectEqual(.saved, try runtime.completeOauthCodeExchange(.{ .operation_id = exchange.operation.id, .server_id = "oauth", .access_token = &access, .refresh_token = &refresh, .expires_at_unix_ms = 90_000 }));
    try std.testing.expect(runtime.finishAuthorization("relogin", null));
    var replacement = (try runtime.prepareConfigurationStep(6, .automatic)).?;
    defer replacement.deinit();
    try std.testing.expect(runtime.failConfigurationApply(6, .rejected));
    harness.unix_seconds = 100;
    try std.testing.expect((try runtime.prepareConfigurationStep(6, .{ .retry_server = "oauth" })) == null);
    try std.testing.expect(runtime.nextOauthExpiry().?.runtime_loaded);
    var binding = (try runtime.beginOauthRefresh("oauth")).started;
    defer binding.deinit();
    try std.testing.expectEqual(.retained_descriptor, binding.runtime_binding);
    try std.testing.expectEqual(@as(u64, 2), binding.consent_epoch);
    const Commit = struct {
        count: usize = 0,
        fn commit(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
        }
    };
    var commit = Commit{};
    var renewed = "new-access-token".*;
    try std.testing.expectEqual(.saved, try runtime.completeOauthRefresh(.{ .operation_id = binding.operation_id, .server_id = "oauth", .access_token = &renewed, .expires_at_unix_ms = 999_000 }, .{ .context = &commit, .commit_fn = Commit.commit }));
    const oauth = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
    try std.testing.expectEqualStrings("ready", oauth.status);
    try std.testing.expectEqual(@as(u64, 2), oauth.grant.?.consent_epoch);
    try std.testing.expectEqual(@as(u64, 2), oauth.grant.?.token_revision);
    try std.testing.expectEqual(@as(usize, 1), commit.count);
    const actual = runtime.state.management.?.runtime_manifest.?.entries[0];
    try std.testing.expectEqualSlices(u8, &original_source, &actual.state.loaded);
    try std.testing.expectEqual(@as(u32, 1), actual.task_references);
    var retry = (try runtime.prepareConfigurationStep(7, .automatic)).?;
    defer retry.deinit();
    try std.testing.expectEqual(.replace, retry.target.kind);
}

test "ready OAuth re-login cancellation preserves grant only before confirmed consent" {
    for ([_]bool{ false, true }) |replace_pending| for ([_]bool{ false, true }) |confirmed| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try testGrantedOauthRuntime(&effects, &harness, true, 90_000);
        defer runtime.deinit();
        var generation: u64 = 3;
        if (replace_pending) {
            var initial = (try runtime.prepareConfigurationStep(generation, .automatic)).?;
            defer initial.deinit();
            var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &initial.preparation)).?;
            try std.testing.expect(runtime.completeConfigurationApply(generation, &initial.preparation, &manifest, null, null, false));
            initial.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
            const current = runtime.state.management.?.desiredRegistry().?.servers[0];
            try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(generation, .{ .server_id = "oauth", .display_name = "OAuth", .negotiation = current.negotiation, .timeout_ms = current.timeout_ms + 1, .url = "https://mcp.example.test/mcp", .client = .{ .pre_registered = .{ .client_id = current.auth.oauth.?.registration.client_id.?, .token_endpoint_auth_method = "none" } } }));
            generation += 1;
        }
        var rejected = (try runtime.prepareConfigurationStep(generation, .automatic)).?;
        defer rejected.deinit();
        try std.testing.expect(runtime.failConfigurationApply(generation, .rejected));
        var start = (try runtime.beginAuthorization(generation, "oauth", "ready-relogin")).?;
        defer start.deinit();
        try std.testing.expect(runtime.advanceAuthorization("ready-relogin", .awaiting_consent));
        const retired_before = effects.deleted;
        if (confirmed) {
            try std.testing.expect((try runtime.authorizeOauth(.{ .attempt_id = 2, .server_id = "oauth", .resource = "https://mcp.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{"files.read"}, .redirect_uri = "http://127.0.0.1:43123/auth/callback" })) == .ready);
            generation += 1;
        }
        try std.testing.expect(runtime.finishAuthorization("ready-relogin", null));
        const oauth = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
        try std.testing.expectEqualStrings(if (confirmed) "awaiting_tokens" else "ready", oauth.status);
        try std.testing.expectEqual(!confirmed, oauth.grant != null);
        if (confirmed) try std.testing.expect(effects.deleted > retired_before) else try std.testing.expectEqual(retired_before, effects.deleted);
        try std.testing.expect(runtime.canBeginAuthorization(generation, "oauth"));
        const pending = try runtime.prepareConfigurationStep(generation, .automatic);
        if (pending) |value| {
            var step = value;
            defer step.deinit();
            try std.testing.expect(confirmed and replace_pending);
            try std.testing.expectEqual(.remove, step.target.kind);
        } else try std.testing.expect(!confirmed or !replace_pending);
    };
}

test "Product MCP manual recovery distinguishes HTTP auth refusal from network failure and stops new-token loops" {
    for ([_]bool{ false, true }) |has_expiry| for ([_]bool{ false, true }) |http_rejection| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try testGrantedOauthRuntime(&effects, &harness, true, if (has_expiry) 90_000 else null);
        defer runtime.deinit();
        var first = (try runtime.prepareConfigurationStep(3, .automatic)).?;
        defer first.deinit();
        try std.testing.expect(runtime.failConfigurationApply(3, .rejected));
        try std.testing.expect(runtime.canBeginAuthorization(3, "oauth"));
        try testOauthRecoveryProjection(&runtime, "failed");
        try std.testing.expect(runtime.nextOauthExpiry() == null);
        const source = configuration.runtimeDescriptorFingerprint(runtime.state.management.?.desiredRegistry().?.servers[0]);
        if (http_rejection) {
            try std.testing.expectEqual(.stale, try runtime.requireOauthReauthorization(.{ .server_id = "oauth", .source_fingerprint = @splat(0), .reason = .http_rejection, .consent_epoch = 1, .token_revision = 1, .challenge_scopes = &.{}, .challenge_scopes_complete = false }));
            try std.testing.expectEqual(.applied, try runtime.requireOauthReauthorization(.{ .server_id = "oauth", .source_fingerprint = source, .reason = .http_rejection, .consent_epoch = 1, .token_revision = 1, .challenge_scopes = &.{}, .challenge_scopes_complete = false }));
            try std.testing.expectEqualStrings("ready", runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.status);
        }
        var retry = try runtime.prepareConfigurationStep(3, .{ .retry_server = "oauth" });
        defer if (retry) |*value| value.deinit();
        if (!http_rejection) {
            try std.testing.expect(retry != null);
            try std.testing.expect(!runtime.state.management.?.oauth_schedule.refreshRequested("oauth"));
            try std.testing.expect(runtime.state.management.?.desiredRegistry().?.oauth_operation == null);
            try std.testing.expect(runtime.failConfigurationApply(3, .rejected));
            continue;
        }
        try std.testing.expect(retry == null);
        try std.testing.expect(runtime.nextOauthExpiry().?.expires_at_unix_ms <= 1000);
        var binding = (try runtime.beginOauthRefresh("oauth")).started;
        defer binding.deinit();
        const Commit = struct {
            fn commit(_: *anyopaque) void {}
        };
        var token = "new-access-token".*;
        try std.testing.expectEqual(.saved, try runtime.completeOauthRefresh(.{ .operation_id = binding.operation_id, .server_id = "oauth", .access_token = &token, .expires_at_unix_ms = 999_000 }, .{ .context = &effects, .commit_fn = Commit.commit }));
        var fresh = (try runtime.prepareConfigurationStep(4, .automatic)).?;
        defer fresh.deinit();
        try std.testing.expect(runtime.failConfigurationApply(4, .rejected));
        harness.unix_seconds = 2000;
        for (0..3) |_| try std.testing.expect(runtime.nextOauthExpiry() == null);
        try std.testing.expectEqual(.stale, try runtime.requireOauthReauthorization(.{ .server_id = "oauth", .source_fingerprint = source, .reason = .http_rejection, .consent_epoch = 1, .token_revision = 1, .challenge_scopes = &.{}, .challenge_scopes_complete = false }));
        try std.testing.expect(try runtime.requestRefresh(false));
        harness.executeQueued();
        try std.testing.expect(runtime.syncRefreshJob());
        try std.testing.expect(runtime.nextOauthExpiry() == null);
        try std.testing.expectEqual(.saved, (try runtime.createHttpServer(4, .{ .display_name = "Unrelated", .url = "https://other.example.test/mcp" })).outcome);
        try std.testing.expect(runtime.nextOauthExpiry() == null);
        try std.testing.expect(runtime.canBeginAuthorization(5, "oauth"));
        // Exercise an actual unrelated add/remove, including the membership
        // epoch and the planner's next-round reopening. It must not refresh
        // the failed OAuth binding after its new token expires.
        var unrelated = (try runtime.prepareConfigurationStep(5, .automatic)).?;
        defer unrelated.deinit();
        try std.testing.expect(!std.mem.eql(u8, unrelated.target.id(), "oauth"));
        var unrelated_manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &unrelated.preparation)).?;
        try std.testing.expect(runtime.completeConfigurationApply(5, &unrelated.preparation, &unrelated_manifest, null, null, false));
        unrelated.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
        const unrelated_id = runtime.state.management.?.desiredRegistry().?.servers[1].id;
        try std.testing.expectEqual(.saved, try runtime.setServerEnabled(5, .{ .server_id = unrelated_id, .enabled = false }));
        var removal = (try runtime.prepareConfigurationStep(6, .automatic)).?;
        defer removal.deinit();
        try std.testing.expectEqual(.remove, removal.target.kind);
        var removed_manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &removal.preparation)).?;
        try std.testing.expect(runtime.completeConfigurationApply(6, &removal.preparation, &removed_manifest, null, null, false));
        removal.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
        try std.testing.expect((try runtime.prepareConfigurationStep(6, .automatic)) == null);
        try std.testing.expect(!runtime.inspectDesiredConfiguration().?.authorization_recovery_pending);
        try std.testing.expect(runtime.nextOauthExpiry() == null);
        // Explicitly withdrawing then restoring this source is a new user
        // intent. Inactive results must not resurrect the previous failure.
        try std.testing.expectEqual(.saved, try runtime.setServerEnabled(6, .{ .server_id = "oauth", .enabled = false }));
        try std.testing.expectEqual(.idle, runtime.state.configuration_apply_state);
        try std.testing.expectEqual(.saved, try runtime.setServerEnabled(7, .{ .server_id = "oauth", .enabled = true }));
        try std.testing.expect(runtime.nextOauthExpiry() != null);
        try std.testing.expect((try runtime.prepareConfigurationStep(8, .automatic)) == null);
        try std.testing.expect(runtime.inspectDesiredConfiguration().?.authorization_recovery_pending);
    };
}

test "cold absence supports consent DCR with a secret and reauthorization through token commit" {
    for ([_][]const u8{ "consent_required", "client_registration_required", "reauth_required" }) |initial_status| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try effects.coldRuntime(&harness, initial_status);
        defer runtime.deinit();
        try std.testing.expectEqual(.current, runtime.state.management.?.inspect().runtime_alignment);
        var start = (try runtime.beginAuthorization(1, "oauth", "attempt")).?;
        defer start.deinit();
        try std.testing.expect(runtime.advanceAuthorization("attempt", .awaiting_consent));
        if (std.mem.eql(u8, initial_status, "client_registration_required")) {
            const begun = try runtime.beginOauthDynamicRegistration(.{ .server_id = "oauth", .resource = "https://mcp.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{"files.read"}, .redirect_uri = "http://127.0.0.1:43123/auth/callback" });
            try std.testing.expect(begun == .started);
            try std.testing.expect(runtime.advanceAuthorization("attempt", .registering));
            var secret = "client-secret".*;
            try std.testing.expectEqual(.saved, try runtime.completeOauthDynamicRegistration(.{ .operation_id = begun.started.id, .server_id = "oauth", .client_id = "issued-client", .token_endpoint_auth_method = "client_secret_basic", .client_secret = &secret }));
            try std.testing.expect(runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.registration.client_secret_ref != null);
        }
        try std.testing.expect((try runtime.authorizeOauth(.{ .attempt_id = 1, .server_id = "oauth", .resource = "https://mcp.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{"files.read"}, .redirect_uri = "http://127.0.0.1:43123/auth/callback" })) == .ready);
        try std.testing.expectEqual(.current, runtime.state.management.?.inspect().runtime_alignment);
        try std.testing.expect(runtime.advanceAuthorization("attempt", .awaiting_browser));
        const exchange = try runtime.beginOauthCodeExchange("oauth");
        try std.testing.expect(exchange == .started);
        try std.testing.expect(runtime.advanceAuthorization("attempt", .exchanging));
        var access = "access-token".*;
        var refresh = "refresh-token".*;
        try std.testing.expectEqual(.saved, try runtime.completeOauthCodeExchange(.{ .operation_id = exchange.started.operation.id, .server_id = "oauth", .access_token = &access, .refresh_token = &refresh, .expires_at_unix_ms = 90_000 }));
        try std.testing.expect(runtime.finishAuthorization("attempt", null));
        const current = runtime.state.management.?.desiredRegistry().?;
        try std.testing.expectEqualStrings("ready", current.servers[0].auth.oauth.?.status);
        const deadline = runtime.state.management.?.oauth_schedule.eligibleAt("oauth", 90_000);
        try std.testing.expectEqual(@as(u64, 67_750), deadline);
        try std.testing.expectEqual(deadline, runtime.nextOauthExpiry().?.expires_at_unix_ms);
        harness.unix_seconds = 80;
        try std.testing.expectEqual(deadline, runtime.state.management.?.oauth_schedule.eligibleAt("oauth", 90_000));
        try std.testing.expectEqual(deadline, runtime.nextOauthExpiry().?.expires_at_unix_ms);
        try std.testing.expectEqual(@as(?u64, 90_000), current.servers[0].auth.oauth.?.grant.?.expires_at_unix_ms);
        harness.unix_seconds = 1;
        // Tokens now require real configuration apply; absence cannot pretend loaded.
        try std.testing.expectEqual(.restart_required, runtime.state.management.?.inspect().runtime_alignment);
        const auth_ref = try std.testing.allocator.dupe(u8, current.servers[0].auth.oauth.?.grant.?.access_token_ref);
        defer std.testing.allocator.free(auth_ref);
        const revision = current.servers[0].auth.oauth.?.grant.?.token_revision;
        const deletion_count = effects.deleted;
        try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(current.generation, .{ .server_id = "oauth", .display_name = "Renamed", .negotiation = "compat_only", .timeout_ms = 2000, .url = "https://mcp.example.test/mcp", .client = if (std.mem.eql(u8, initial_status, "client_registration_required")) .dynamic_registration else .{ .pre_registered = .{ .client_id = "client" } } }));
        const edited = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
        try std.testing.expectEqualStrings(auth_ref, edited.grant.?.access_token_ref);
        try std.testing.expectEqual(revision, edited.grant.?.token_revision);
        try std.testing.expectEqual(deletion_count, effects.deleted);
        if (std.mem.eql(u8, initial_status, "client_registration_required")) try std.testing.expect(edited.registration.client_secret_ref != null);
        const edited_generation = runtime.state.management.?.desiredRegistry().?.generation;
        const replacement: configuration.UpdateOauthHttpConnectionInput = .{
            .server_id = "oauth",
            .display_name = "Replacement",
            .negotiation = "automatic",
            .timeout_ms = 2000,
            .url = "https://other.example.test/mcp",
            .client = .{ .pre_registered = .{ .client_id = "other-client" } },
        };
        // A change that is not saved is recorded once, with where it stopped:
        // whether the environment refused the write or it failed otherwise.
        var records: @import("metawork_log_contract").testing.Records = .{ .only = .@"mcp.operation_failed" };
        runtime.ports.log_sink = records.sink();
        defer runtime.ports.log_sink = null;
        effects.registry_effect = .failed;
        try std.testing.expectEqual(.rejected, try runtime.updateOauthHttpConnection(edited_generation, replacement));
        try std.testing.expectEqualStrings(auth_ref, runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.grant.?.access_token_ref);
        try std.testing.expectEqual(deletion_count, effects.deleted);
        effects.registry_effect = .environment_failed;
        try std.testing.expectEqual(.rejected, try runtime.updateOauthHttpConnection(edited_generation, replacement));
        try std.testing.expectEqual(@as(usize, 2), records.count);
        try records.expect(0, .@"mcp.operation_failed", .@"error", .{ .operation = "update", .stage = "registry", .origin = "unknown" });
        try records.expect(1, .@"mcp.operation_failed", .@"error", .{ .operation = "update", .stage = "registry", .origin = "environment" });
        effects.registry_effect = .committed;
        try std.testing.expectEqual(.saved, try runtime.updateOauthHttpConnection(edited_generation, replacement));
        const replaced = runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?;
        try std.testing.expect(replaced.grant == null and replaced.consent == null and replaced.registration.client_secret_ref == null);
        try std.testing.expectEqualStrings("consent_required", replaced.status);
        try std.testing.expect(effects.deleted >= deletion_count + 2);
    }
}

test "catalog refresh waits for OAuth marker without timer spin and resumes on release" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try effects.coldRuntime(&harness, "client_registration_required");
    defer runtime.deinit();
    var start = (try runtime.beginAuthorization(1, "oauth", "attempt")).?;
    defer start.deinit();
    try std.testing.expect(runtime.advanceAuthorization("attempt", .awaiting_consent));
    const begin = try runtime.beginOauthDynamicRegistration(.{ .server_id = "oauth", .resource = "https://mcp.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{"files.read"}, .redirect_uri = "http://127.0.0.1:43123/auth/callback" });
    try std.testing.expect(begin == .started);
    try std.testing.expect(!(try runtime.requestRefresh(false)));
    // A previously elapsed retry floor must not turn the transaction wait into
    // a one-millisecond loop. Spurious timer deliveries remain harmless.
    runtime.state.refresh_not_before_ms = 1;
    for (0..5) |_| {
        harness.now_ms += 1;
        _ = runtime.onRefreshTimer();
        try std.testing.expect(harness.armed_deadline_ms == null);
        try std.testing.expect(runtime.state.refresh_pending != null and harness.queued == null);
    }
    try std.testing.expectEqual(.saved, try runtime.recoverOauthOperation(begin.started.id));
    try std.testing.expect(runtime.state.refresh_pending == null and harness.queued != null);
    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
    try std.testing.expectEqual(@as(usize, 1), harness.activations);
}

fn testEmptyRuntime(harness: *TestHarness) !Runtime {
    const allocator = std.testing.allocator;
    const preparation: configuration.Preparation = .{ .allocator = allocator, .state = .empty };
    var manifest = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
    return testRuntimeWithManifest(harness, &manifest);
}

fn testRuntimeWithManifest(harness: *TestHarness, manifest: ?*configuration.RuntimeManifest) !Runtime {
    const allocator = std.testing.allocator;
    const management = try configuration.ManagementPort.init(allocator, .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &.{},
    }, .{
        .persistence = .{ .available = true },
        .credentials = .{ .available = true },
        .limits = test_limits,
        .runtime_manifest = manifest,
    });
    return Runtime.init(allocator, harness.ports(), .{
        .preparation = .{ .allocator = allocator, .state = .empty },
        .activation = null,
        .activation_failed = false,
        .management = management,
        .admission = .{ .ready = .{ .selection = null, .catalog_generation = null } },
        .host_capabilities = .{},
        .committed = true,
    });
}

test "pending refresh retains its first cause through coalescing and executor deferral" {
    var harness = TestHarness{ .failed_enqueues = 1 };
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();

    var records: log.testing.Records = .{};
    runtime.ports.log_sink = records.sink();
    // Lifecycle sync observes expiry first. A timer and a user request can
    // arrive before the executor accepts the very same pending refresh.
    runtime.state.expiry_deadline_ms = harness.now_ms;
    try std.testing.expect(runtime.syncFreshness());
    try std.testing.expectEqual(.ttl_expired, runtime.state.refresh_pending.?);
    try std.testing.expectEqual(0, runtime.refresh_log.counts.starts.get(.ttl_expired));
    try std.testing.expect(!(try runtime.requestRefresh(false)));
    harness.now_ms = harness.armed_deadline_ms.?;
    try std.testing.expect(runtime.onRefreshTimer());
    try std.testing.expect(!(try runtime.requestRefresh(false)));
    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
    try std.testing.expectEqual(1, runtime.refresh_log.counts.starts.get(.ttl_expired));
    try std.testing.expectEqual(0, runtime.refresh_log.counts.starts.get(.user));

    harness.now_ms += 10_000;
    runtime.state.refresh_deadline_ms = harness.now_ms;
    try std.testing.expect(runtime.onRefreshTimer());
    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
    try std.testing.expectEqual(2, runtime.refresh_log.counts.starts.get(.ttl_expired));

    harness.now_ms += 10_000;
    try std.testing.expect(runtime.recoverExpiredCatalog());
    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
    try std.testing.expectEqual(1, runtime.refresh_log.counts.starts.get(.catalog_blocked));
    // The completion floor defers one new request. Timer attempts to resume
    // that request are not additional deferrals or refresh starts.
    try std.testing.expect(!(try runtime.requestRefresh(false)));
    try std.testing.expect(runtime.onRefreshTimer());
    harness.now_ms = harness.armed_deadline_ms.?;
    try std.testing.expect(runtime.onRefreshTimer());
    try finishTestRefresh(&runtime, &harness, .{ .unavailable = .refresh_rejected });
    runtime.beginShutdown();
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"mcp.refresh_stats", .info, .{ .by_ttl_expired = 2, .by_user = 1, .by_catalog_blocked = 1, .coalesced = 2, .deferred = 1, .succeeded = 3, .retained = 1, .failed = 0 });
}

const test_server_id = "mcp-0123456789abcdefabcd";
const ActivationServer = agent.mcp.catalog.ActivationServer;

fn testHealth(id: []const u8, state: agent.mcp.catalog.ActivationServerState) ActivationServer {
    return .{
        .id = id,
        .binding_identity = @splat(1),
        .state = state,
        .configured_tool_count = 1,
        .selected_tool_count = @intFromBool(state == .ready),
        .issue_count = @intFromBool(state != .ready),
    };
}

fn testCatalogServer(ttl_ms: u64) agent.McpCatalogServer {
    return .{ .binding_identity = @splat(1), .namespace = "private-log-sentinel", .fresh = true, .ttl_remaining_ms = ttl_ms, .tool_offset = 0, .tool_count = 0 };
}

fn testActivation(harness: *TestHarness, health: []const ActivationServer, catalog: []const agent.McpCatalogServer) !*agent.McpActivation {
    const Clock = struct {
        fn now(context: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            std.debug.assert(clock == .awake);
            return .{ .nanoseconds = @as(i96, TestHarness.now(context).?) * std.time.ns_per_ms };
        }
        const vtable = blk: {
            var v = std.Io.failing.vtable.*;
            v.now = now;
            break :blk v;
        };
    };
    var available: usize = 0;
    var ready: usize = 0;
    for (health) |server| {
        available += @intFromBool(server.state != .unavailable);
        ready += @intFromBool(server.state == .ready);
    }
    const state: agent.mcp.catalog.ActivationState = if (available == 0) .unavailable else if (ready == health.len) .ready else .degraded;
    return agent.mcp.catalog.activationFromWire(std.testing.allocator, .{ .userdata = harness, .vtable = &Clock.vtable }, .{
        .registry_generation = 1,
        .state = state,
        .projection = .{ .owner_id = 1, .generation = 1, .observed_age_ns = 0, .servers = catalog, .tools = &.{}, .issues = &.{} },
        .selection = null,
        .published_servers = health,
        .published_tools = &.{},
    });
}

fn finishTestRefresh(runtime: *Runtime, harness: *TestHarness, outcome: agent.McpActivationOutcome) !void {
    harness.activation_outcome = outcome;
    harness.executeQueued();
    harness.activation_outcome = .empty;
    try std.testing.expect(runtime.syncRefreshJob());
}

test "refresh compares server health before releasing activation" {
    var records: log.testing.Records = .{ .only = .@"mcp.server_state_changed" };
    var harness = TestHarness{};
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    runtime.ports.log_sink = records.sink();

    for ([_]agent.mcp.catalog.ActivationServerState{ .ready, .unavailable, .unavailable, .ready }) |state| {
        harness.now_ms += 10_000;
        try std.testing.expect(try runtime.requestRefresh(false));
        try finishTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &.{testHealth(test_server_id, state)}, &.{}) });
    }
    runtime.beginShutdown();
    try std.testing.expectEqual(2, records.count);
    try records.expect(0, .@"mcp.server_state_changed", .warn, .{ .mcp_server_id = test_server_id, .from = "ready", .to = "unavailable", .cause = "refresh", .origin = "unknown", .selected_tool_count = 0, .issue_count = 1 });
    try records.expect(1, .@"mcp.server_state_changed", .info, .{ .mcp_server_id = test_server_id, .from = "unavailable", .to = "ready", .cause = "refresh", .origin = "unknown", .selected_tool_count = 1, .issue_count = 0 });
}

test "MCP ten-second catalog refreshes every 7500ms and resets hourly stats" {
    var records: log.testing.Records = .{};
    var harness = TestHarness{};
    var runtime = try testRuntimeWithManifest(&harness, null);
    defer runtime.deinit();
    runtime.ports.log_sink = records.sink();
    const servers = [_]ActivationServer{ testHealth(test_server_id, .ready), testHealth("private-log-sentinel", .ready) };
    const catalog = [_]agent.McpCatalogServer{ testCatalogServer(10_000), testCatalogServer(0) };
    runtime.replaceActivation(.{ .apply = try testActivation(&harness, &servers, &catalog) });
    runtime.updateRefreshDeadline();
    runtime.rearmRefreshTimer();
    for (0..481) |index| {
        const deadline = harness.armed_deadline_ms.?;
        try std.testing.expectEqual(harness.now_ms + 7_500, deadline);
        harness.now_ms = deadline;
        try std.testing.expect(runtime.onRefreshTimer());
        try finishTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &servers, &catalog) });
        try std.testing.expectEqual(@intFromBool(index >= 479), records.count);
    }
    runtime.beginShutdown();
    try std.testing.expectEqual(2, records.count);
    try records.expect(0, .@"mcp.refresh_stats", .info, .{ .period_s = 3600, .by_ttl_expired = 480, .by_retry = 0, .by_user = 0, .by_catalog_blocked = 0, .by_apply = 0, .coalesced = 0, .deferred = 0, .succeeded = 480, .retained = 0, .failed = 0, .server_count = 2, .min_ttl_ms = 10000, .zero_ttl_servers = 1, .state_changes_suppressed = 0 });
    try records.expect(1, .@"mcp.refresh_stats", .info, .{ .period_s = 7, .by_ttl_expired = 1, .succeeded = 1, .server_count = 2, .min_ttl_ms = 10000 });
}

test "whole refresh failure reports every lost server and preserves recovery across periods" {
    var records: log.testing.Records = .{};
    var harness = TestHarness{};
    var runtime = try testRuntimeWithManifest(&harness, null);
    defer runtime.deinit();
    runtime.ports.log_sink = records.sink();
    const other = "private-log-sentinel";
    const servers = [_]ActivationServer{ testHealth(test_server_id, .ready), testHealth(other, .degraded) };
    runtime.replaceActivation(.{ .apply = try testActivation(&harness, &servers, &.{}) });

    harness.now_ms += std.time.ms_per_hour;
    try std.testing.expect(try runtime.requestRefresh(false));
    try finishTestRefresh(&runtime, &harness, .{ .unavailable = .binding_mismatch });
    try std.testing.expectEqual(3, records.count);
    try records.expect(0, .@"mcp.server_state_changed", .warn, .{ .mcp_server_id = test_server_id, .from = "ready", .to = "unavailable", .cause = "refresh", .origin = "internal", .selected_tool_count = 0, .issue_count = 0 });
    try records.expect(1, .@"mcp.server_state_changed", .warn, .{ .mcp_server_id = null, .from = "degraded", .to = "unavailable", .cause = "refresh", .origin = "internal" });
    try records.expect(2, .@"mcp.refresh_stats", .info, .{ .failed = 1, .server_count = 2, .min_ttl_ms = null });

    for (0..4) |i| {
        harness.now_ms = harness.armed_deadline_ms.?;
        try std.testing.expect(runtime.onRefreshTimer());
        try finishTestRefresh(&runtime, &harness, .{ .unavailable = if (i == 3) .invalid_selection else .refresh_failed });
    }
    try std.testing.expectEqual(4, records.count);
    try records.expect(3, .@"mcp.refresh_paused", .@"error", .{ .reason = "consecutive_failures", .failures = 5, .origin = "internal" });
    harness.now_ms += 10_000;
    try std.testing.expect(try runtime.requestRefresh(false));
    try finishTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, servers[0..1], &.{}) });
    try records.expect(4, .@"mcp.server_state_changed", .info, .{ .mcp_server_id = test_server_id, .from = "unavailable", .to = "ready", .cause = "refresh", .origin = "unknown" });
    harness.now_ms += 10_000;
    try std.testing.expect(try runtime.requestRefresh(false));
    try finishTestRefresh(&runtime, &harness, .empty);
    runtime.beginShutdown();
    try std.testing.expectEqual(6, records.count);
    try records.expect(5, .@"mcp.refresh_stats", .info, .{ .by_retry = 4, .by_user = 2, .succeeded = 2, .failed = 4, .server_count = 0 });
}

test "accepted MCP apply failures log once at Product settlement" {
    var records: log.testing.Records = .{ .only = .@"mcp.apply_finished" };
    var harness = TestHarness{};
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    runtime.ports.log_sink = records.sink();
    for ([_]configuration.RuntimeApplyFailure{ .rejected, .preparation }, 0..) |reason, i| {
        try std.testing.expect(try runtime.beginConfigurationApply(1));
        try std.testing.expect(runtime.failConfigurationApply(1, reason));
        try std.testing.expect(!runtime.failConfigurationApply(1, reason));
        try records.expect(i, .@"mcp.apply_finished", .@"error", .{
            .outcome = if (reason == .rejected) "rejected" else "failed",
            .reason = @tagName(reason),
            .origin = if (reason == .rejected) "external_service" else "internal",
        });
    }
    try std.testing.expectEqual(2, records.count);
}

test "uncertain apply pauses once and idle shutdown emits no refresh stats" {
    var records: log.testing.Records = .{};
    var harness = TestHarness{};
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    runtime.ports.log_sink = records.sink();
    for (0..2) |_| {
        try std.testing.expect(try runtime.beginConfigurationApply(1));
        try std.testing.expect(runtime.failConfigurationApply(1, .unknown));
    }
    harness.now_ms += 2 * std.time.ms_per_hour;
    runtime.beginShutdown();
    try std.testing.expectEqual(3, records.count);
    try records.expect(0, .@"mcp.refresh_paused", .@"error", .{ .reason = "apply_outcome_unknown", .failures = 0, .origin = "unknown" });
    for (1..3) |i| try records.expect(i, .@"mcp.apply_finished", .@"error", .{ .outcome = "unknown", .reason = "unknown", .origin = "unknown" });
}

test "acceptance: refresh stats count a loaded server before its first catalog succeeds" {
    const allocator = std.testing.allocator;
    var server: configuration.ServerWire = .{
        .id = test_server_id,
        .namespace = "private_server",
        .display_name = "Private Server Name",
        .enabled = true,
        .negotiation = "automatic",
        .timeout_ms = 1000,
        .transport = .{ .kind = "streamable_http", .url = "https://example.test/private/mcp" },
        .auth = .{ .kind = "none", .oauth = null },
        .connection_approval = null,
        .tools = &.{},
    };
    const fingerprint = configuration.connectionFingerprint(server);
    server.connection_approval = .{ .fingerprint = &fingerprint };
    var disabled = server;
    disabled.id = "disabled";
    disabled.namespace = "disabled";
    disabled.enabled = false;
    var servers = [_]configuration.ServerWire{ server, disabled };
    const registry: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &servers,
    };
    var bytes: [8192]u8 = undefined;
    const encoded = try configuration.encode(&bytes, registry, test_limits);
    var initial_preparation = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
    var manifest = (try configuration.RuntimeManifest.candidate(allocator, &.{ .allocator = allocator, .state = .empty })).?;
    var startup = (try Startup.prepare(allocator, .{
        .preparation = &initial_preparation,
        .management = .{
            .persistence = .{ .available = true },
            .credentials = .{ .available = true },
            .limits = test_limits,
            .runtime_manifest = &manifest,
        },
    })).?;
    var harness: TestHarness = .{};
    var records: log.testing.Records = .{};
    var ports = harness.ports();
    ports.log_sink = records.sink();
    var runtime = startup.takeRuntime(ports);
    defer runtime.deinit();
    try std.testing.expect(runtime.syncInitialHealth());

    var preparation = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
    var installed = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
    var apply_completed = false;
    defer if (!apply_completed) {
        preparation.deinit();
        installed.deinit();
    };
    try std.testing.expectEqual(@as(usize, 2), installed.entries.len);
    try std.testing.expect(installed.entries[0].state == .loaded);
    try std.testing.expect(installed.entries[1].state.absent == .disabled);
    try std.testing.expect(try runtime.beginConfigurationApply(1));
    try std.testing.expect(runtime.completeConfigurationApply(1, &preparation, &installed, null, null, true));
    apply_completed = true;
    try std.testing.expect(runtime.state.management.?.runtime_manifest.?.entries[0].state == .loaded);

    try records.expect(0, .@"mcp.apply_finished", .info, .{ .outcome = "applied", .reason = "activation_unavailable", .origin = "unknown" });
    records.count = 0;
    harness.now_ms += std.time.ms_per_hour;
    try finishTestRefresh(&runtime, &harness, .{ .unavailable = .binding_mismatch });
    runtime.beginShutdown();
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"mcp.refresh_stats", .info, .{
        .period_s = 3600,
        .by_apply = 1,
        .failed = 1,
        .min_ttl_ms = null,
    });
    try records.expect(0, .@"mcp.refresh_stats", .info, .{ .server_count = 1 });
}

test "server change limit is per ID and resets after reporting" {
    var records: log.testing.Records = .{};
    var harness = TestHarness{};
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    runtime.ports.log_sink = records.sink();
    const other = "private-log-sentinel";
    const start = harness.now_ms;
    runtime.replaceActivation(.{ .apply = try testActivation(&harness, &.{ testHealth(test_server_id, .ready), testHealth(other, .ready) }, &.{}) });
    for (0..12) |i| {
        records.count = 0;
        harness.now_ms += 10_000;
        if (i == 11) harness.now_ms = start + std.time.ms_per_hour;
        try std.testing.expect(try runtime.requestRefresh(false));
        const health = [_]ActivationServer{ testHealth(test_server_id, if (i % 2 == 0) .degraded else .ready), testHealth(other, if (i == 11) .degraded else .ready) };
        try finishTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &health, &.{}) });
        if (i < 10) try std.testing.expectEqual(1, records.count);
        if (i == 10) try std.testing.expectEqual(0, records.count);
    }
    try std.testing.expectEqual(2, records.count);
    try records.expect(0, .@"mcp.server_state_changed", .warn, .{ .mcp_server_id = null, .from = "ready", .to = "degraded", .cause = "refresh", .origin = "unknown" });
    try records.expect(1, .@"mcp.refresh_stats", .info, .{ .state_changes_suppressed = 2, .by_user = 12 });
    runtime.replaceActivation(.{ .apply = try testActivation(&harness, &.{testHealth(test_server_id, .degraded)}, &.{}) });
    try std.testing.expectEqual(3, records.count);
    try records.expect(2, .@"mcp.server_state_changed", .warn, .{ .mcp_server_id = test_server_id, .from = "ready", .to = "degraded", .cause = "apply", .origin = "unknown" });
}

test "Product MCP automatic failures back off then pause until explicit refresh" {
    var harness = TestHarness{ .activation_outcome = .{ .unavailable = .refresh_failed } };
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    try std.testing.expect(try runtime.requestRefresh(false));
    var previous_delay: u64 = 0;
    for (0..5) |index| {
        harness.executeQueued();
        try std.testing.expect(runtime.syncRefreshJob());
        try std.testing.expectEqual(index + 1, harness.activations);
        if (index == 4) break;
        const deadline = harness.armed_deadline_ms orelse return error.TestUnexpectedResult;
        const delay = deadline - harness.now_ms;
        try std.testing.expect(delay > previous_delay);
        previous_delay = delay;
        // A new Task's freshness recovery cannot skip the backoff.
        _ = runtime.recoverExpiredCatalog();
        try std.testing.expect(harness.queued == null);
        harness.now_ms = deadline;
        _ = runtime.onRefreshTimer();
        try std.testing.expect(harness.queued != null);
    }
    try std.testing.expect(runtime.state.refresh_paused);
    try std.testing.expectEqual(1, runtime.refresh_log.counts.starts.get(.user));
    try std.testing.expectEqual(4, runtime.refresh_log.counts.starts.get(.retry));
    for (0..8) |_| {
        harness.now_ms += 60_000;
        _ = runtime.onRefreshTimer();
        _ = runtime.recoverExpiredCatalog();
        try std.testing.expect(harness.queued == null);
    }
    try std.testing.expectEqual(@as(usize, 5), harness.activations);
    harness.activation_outcome = .empty;
    try std.testing.expect(try runtime.requestRefresh(false));
    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
    try std.testing.expect(!runtime.state.refresh_paused);
    try std.testing.expectEqual(@as(u8, 0), runtime.state.refresh_failures);
}

test "Product MCP timer arm failure is observable and recovery clears it" {
    var harness = TestHarness{ .failed_enqueues = 1, .arm_succeeds = false };
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    try std.testing.expectError(error.QueueFull, runtime.requestRefresh(false));
    try std.testing.expect(runtime.state.refresh_schedule_failed);
    try std.testing.expect(runtime.takeChanged());
    harness.arm_succeeds = true;
    runtime.rearmRefreshTimer();
    try std.testing.expect(!runtime.state.refresh_schedule_failed);
    try std.testing.expect(runtime.takeChanged());
    harness.now_ms = harness.armed_deadline_ms.?;
    _ = runtime.onRefreshTimer();
    harness.executeQueued();
    _ = runtime.syncRefreshJob();
}

test "Product MCP rejected refresh keeps its original expiry even across retry backoff" {
    var harness = TestHarness{ .activation_outcome = .{ .unavailable = .refresh_rejected } };
    var runtime = try testEmptyRuntime(&harness);
    defer runtime.deinit();
    runtime.state.expiry_deadline_ms = 1_000;
    try std.testing.expect(try runtime.requestRefresh(false));
    harness.executeQueued();
    _ = runtime.syncRefreshJob();
    try std.testing.expect(runtime.newTaskAuthorityReady());
    try std.testing.expectEqual(@as(?u64, 1_000), runtime.state.expiry_deadline_ms);
    try std.testing.expectEqual(@as(?u64, 1_000), harness.armed_deadline_ms);
    harness.now_ms = 1_000;
    _ = runtime.onRefreshTimer();
    try std.testing.expect(!runtime.newTaskAuthorityReady());
    try std.testing.expect(harness.queued == null);
    try std.testing.expectEqual(@as(?u64, 1_000), runtime.state.expiry_deadline_ms);
    harness.now_ms = 1_100;
    _ = runtime.onRefreshTimer();
    try std.testing.expect(harness.queued != null);
    harness.executeQueued();
    _ = runtime.syncRefreshJob();
}

const test_limits: configuration.Limits = .{
    .max_servers = 4,
    .max_tools_per_server = 8,
    .max_namespace_bytes = 128,
    .max_credential_locators = 16,
    .max_runtime_secrets_per_server = 8,
    .max_runtime_secret_bytes_per_server = 4096,
};

fn fillTestMcpIdentity(_: ?*anyopaque, bytes: *[16]u8) bool {
    bytes.* = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    return true;
}

test "Product MCP secret validation preserves target transport and authority checks" {
    for ([_]bool{ true, false }) |stdio| {
        var limits = test_limits;
        limits.max_credential_secret_bytes = if (stdio) 4096 else 8192;
        var slots = [_]configuration.SecretSlotWire{.{ .name = "TOKEN", .credential_ref = null }};
        var servers = [_]configuration.ServerWire{.{
            .id = "fixture",
            .namespace = "fixture",
            .display_name = "Fixture",
            .enabled = false,
            .negotiation = "automatic",
            .timeout_ms = 1000,
            .transport = if (stdio)
                .{ .kind = "stdio", .command = "fixture-mcp", .environment = &slots }
            else
                .{ .kind = "streamable_http", .url = "https://mcp.example.test/rpc", .headers = &slots },
            .auth = .{ .kind = "static", .oauth = null },
            .connection_approval = null,
            .tools = &.{},
        }};
        const fingerprint = configuration.connectionFingerprint(servers[0]);
        servers[0].connection_approval = .{ .fingerprint = &fingerprint };
        var harness = TestHarness{};
        var runtime = Runtime.init(std.testing.allocator, harness.ports(), .{
            .preparation = .{ .allocator = std.testing.allocator, .state = .empty },
            .activation = null,
            .activation_failed = false,
            .management = try configuration.ManagementPort.init(std.testing.allocator, .{
                .schema_version = configuration.schema_version,
                .generation = 1,
                .oauth_operation = null,
                .servers = &servers,
            }, .{
                .persistence = .{ .available = true },
                .credentials = .{ .available = true },
                .limits = limits,
            }),
            .admission = .{ .ready = .{ .selection = null, .catalog_generation = null } },
            .host_capabilities = .{ .secret_capture = true },
        });
        defer runtime.deinit();
        try std.testing.expect(!runtime.capabilities().host.secret_capture);
        try std.testing.expectEqual(0, runtime.capabilities().secret_max_bytes);
        try std.testing.expect(runtime.syncInitialHealth());
        try std.testing.expect(runtime.capabilities().host.secret_capture);
        try std.testing.expectEqual(limits.max_credential_secret_bytes, runtime.capabilities().secret_max_bytes);

        const target: McpSecretCaptureTarget = if (stdio)
            .{ .stdio_environment = "token" }
        else
            .{ .http_header = "token" };
        const mismatched: McpSecretCaptureTarget = if (stdio)
            .{ .http_header = "TOKEN" }
        else
            .{ .stdio_environment = "TOKEN" };
        try runtime.validateSecretCapture(1, "fixture", target);
        try std.testing.expectError(error.McpManagementUnavailable, runtime.validateSecretCapture(1, "fixture", mismatched));
        try std.testing.expectError(error.McpManagementUnavailable, runtime.validateSecretCapture(1, "fixture", .oauth_client_secret));
        try std.testing.expectError(error.McpManagementUnavailable, runtime.validateSecretCapture(2, "fixture", target));
        try std.testing.expectError(error.McpManagementUnavailable, runtime.validateSecretCapture(1, "missing", target));
        const missing: McpSecretCaptureTarget = if (stdio)
            .{ .stdio_environment = "MISSING" }
        else
            .{ .http_header = "MISSING" };
        try std.testing.expectError(error.McpManagementUnavailable, runtime.validateSecretCapture(1, "fixture", missing));

        const desired = runtime.state.management.?.desiredRegistry().?;
        desired.servers[0].connection_approval = null;
        try std.testing.expectError(error.McpManagementUnavailable, runtime.validateSecretCapture(1, "fixture", target));
    }
}

test "Product MCP Runtime retains refresh requested during apply and starts it on settlement" {
    const allocator = std.testing.allocator;
    const registry: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &.{},
    };
    var management = try configuration.ManagementPort.init(
        allocator,
        registry,
        .{
            .persistence = .{ .available = true },
            .credentials = .{ .available = true },
            .limits = test_limits,
        },
    );
    var management_owned = true;
    defer if (management_owned) management.deinit();
    var harness = TestHarness{};
    var runtime = Runtime.init(
        allocator,
        harness.ports(),
        .{
            .preparation = .{ .allocator = allocator, .state = .empty },
            .activation = null,
            .activation_failed = false,
            .management = management,
            .admission = .{ .ready = .{
                .selection = null,
                .catalog_generation = null,
            } },
            .host_capabilities = .{},
        },
    );
    management_owned = false;
    defer runtime.deinit();

    try std.testing.expect(runtime.syncInitialHealth());
    try std.testing.expect(try runtime.beginConfigurationApply(1));
    try std.testing.expect(!try runtime.requestRefresh(true));
    try std.testing.expect(runtime.state.refresh_pending != null);
    try std.testing.expect(!runtime.hasRefreshJob());

    try std.testing.expect(runtime.failConfigurationApply(1, .preparation));
    try std.testing.expect(runtime.state.refresh_pending == null);
    try std.testing.expect(runtime.hasRefreshJob());
    try std.testing.expect(harness.queued != null);

    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
    try std.testing.expect(!runtime.hasRefreshJob());
    try std.testing.expectEqual(@as(usize, 1), harness.notifications);
}

test "Product MCP Runtime retries a pending refresh after executor enqueue failure" {
    const allocator = std.testing.allocator;
    const registry: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &.{},
    };
    var management = try configuration.ManagementPort.init(
        allocator,
        registry,
        .{
            .persistence = .{ .available = true },
            .credentials = .{ .available = true },
            .limits = test_limits,
        },
    );
    var management_owned = true;
    defer if (management_owned) management.deinit();
    var harness = TestHarness{ .failed_enqueues = 1 };
    var runtime = Runtime.init(
        allocator,
        harness.ports(),
        .{
            .preparation = .{ .allocator = allocator, .state = .empty },
            .activation = null,
            .activation_failed = false,
            .management = management,
            .admission = .{ .ready = .{
                .selection = null,
                .catalog_generation = null,
            } },
            .host_capabilities = .{},
        },
    );
    management_owned = false;
    defer runtime.deinit();

    try std.testing.expect(runtime.syncInitialHealth());
    try std.testing.expectError(error.QueueFull, runtime.requestRefresh(true));
    try std.testing.expect(runtime.state.refresh_pending != null);
    try std.testing.expect(!runtime.hasRefreshJob());
    try std.testing.expectEqual(@as(?u64, 1_100), harness.armed_deadline_ms);

    try std.testing.expect(runtime.onRefreshTimer());
    try std.testing.expect(runtime.state.refresh_pending != null);
    try std.testing.expect(harness.queued == null);
    harness.now_ms = 1_100;
    try std.testing.expect(runtime.onRefreshTimer());
    try std.testing.expect(runtime.state.refresh_pending == null);
    try std.testing.expect(runtime.hasRefreshJob());
    try std.testing.expect(harness.queued != null);
    harness.executeQueued();
    try std.testing.expect(runtime.syncRefreshJob());
}

test "Product MCP Runtime releases a prepared mutation rejected during apply" {
    const allocator = std.testing.allocator;
    const registry: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &.{},
    };
    var management = try configuration.ManagementPort.init(
        allocator,
        registry,
        .{
            .persistence = .{ .available = true },
            .credentials = .{ .available = true },
            .identity_generator = .{
                .available = true,
                .fill_fn = fillTestMcpIdentity,
            },
            .limits = test_limits,
        },
    );
    var management_owned = true;
    defer if (management_owned) management.deinit();
    var harness = TestHarness{};
    var runtime = Runtime.init(
        allocator,
        harness.ports(),
        .{
            .preparation = .{ .allocator = allocator, .state = .empty },
            .activation = null,
            .activation_failed = false,
            .management = management,
            .admission = .{ .ready = .{
                .selection = null,
                .catalog_generation = null,
            } },
            .host_capabilities = .{},
        },
    );
    management_owned = false;
    defer runtime.deinit();

    try std.testing.expect(runtime.syncInitialHealth());
    try std.testing.expect(try runtime.beginConfigurationApply(1));
    try std.testing.expectEqual(
        configuration.ManagementOutcome.rejected,
        (try runtime.createHttpServer(1, .{
            .display_name = "Prepared while applying",
            .url = "https://mcp.example.test/rpc",
        })).outcome,
    );
    try std.testing.expectEqual(@as(u64, 1), runtime.state.management.?.inspect().desired_generation);
}

test "Product MCP apply keeps stale ownership and settles late success without reopening shutdown" {
    for ([_]bool{ false, true }) |shutdown| {
        const allocator = std.testing.allocator;
        const registry: configuration.RegistryWire = .{
            .schema_version = configuration.schema_version,
            .generation = 1,
            .oauth_operation = null,
            .servers = &.{},
        };
        const management = try configuration.ManagementPort.init(allocator, registry, .{
            .persistence = .{ .available = true },
            .credentials = .{ .available = true },
            .limits = test_limits,
        });
        var harness = TestHarness{};
        var runtime = Runtime.init(allocator, harness.ports(), .{
            .preparation = .{ .allocator = allocator, .state = .empty },
            .activation = null,
            .activation_failed = false,
            .management = management,
            .admission = .{ .ready = .{ .selection = null, .catalog_generation = null } },
            .host_capabilities = .{},
        });
        defer {
            runtime.beginShutdown();
            if (harness.queued != null) harness.executeQueued();
            if (runtime.hasRefreshJob()) _ = runtime.syncRefreshJob();
            runtime.deinit();
        }
        _ = runtime.syncInitialHealth();
        try std.testing.expect(try runtime.beginConfigurationApply(1));
        var bytes: [configuration.max_store_bytes]u8 = undefined;
        const encoded = try configuration.encode(&bytes, registry, test_limits);
        var preparation = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
        var preparation_owned = true;
        defer if (preparation_owned) preparation.deinit();
        var manifest = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
        var manifest_owned = true;
        defer if (manifest_owned) manifest.deinit();

        try std.testing.expect(!runtime.completeConfigurationApply(2, &preparation, &manifest, null, null, false));
        try std.testing.expectEqual(@as(?u64, 1), preparation.generation());
        try std.testing.expectEqual(McpConfigurationApplyState.applying, runtime.state.configuration_apply_state);
        if (shutdown) runtime.beginShutdown();
        try std.testing.expect(runtime.completeConfigurationApply(1, &preparation, &manifest, null, null, !shutdown));
        preparation_owned = false;
        manifest_owned = false;
        try std.testing.expectEqual(@as(?u64, 1), runtime.state.preparation.generation());
        try std.testing.expectEqual(configuration.RuntimeAlignment.current, runtime.state.management.?.inspect().runtime_alignment);
        try std.testing.expectEqual(McpConfigurationApplyState.idle, runtime.state.configuration_apply_state);
        try std.testing.expectEqual(if (shutdown) McpAdmissionBlockReason.shutting_down else .activation_unavailable, runtime.state.admission.blocked);
        try std.testing.expect(runtime.state.activation == null);
        try std.testing.expectEqual(!shutdown, harness.queued != null);
        try std.testing.expectEqual(!shutdown, runtime.hasRefreshJob());
        try std.testing.expectEqual(@intFromBool(!shutdown), runtime.refresh_log.counts.starts.get(.after_apply));
        try std.testing.expect(!runtime.selectionForNewTask().available);
    }
}

test "Product MCP Runtime wakes retained auth delivery when apply releases the boundary" {
    const allocator = std.testing.allocator;
    const registry: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &.{},
    };
    var management = try configuration.ManagementPort.init(
        allocator,
        registry,
        .{
            .persistence = .{ .available = true },
            .credentials = .{ .available = true },
            .limits = test_limits,
        },
    );
    var management_owned = true;
    defer if (management_owned) management.deinit();
    var harness = TestHarness{};
    var runtime = Runtime.init(
        allocator,
        harness.ports(),
        .{
            .preparation = .{ .allocator = allocator, .state = .empty },
            .activation = null,
            .activation_failed = false,
            .management = management,
            .admission = .{ .ready = .{
                .selection = null,
                .catalog_generation = null,
            } },
            .host_capabilities = .{},
        },
    );
    management_owned = false;
    defer runtime.deinit();

    try std.testing.expect(runtime.syncInitialHealth());
    try std.testing.expect(try runtime.beginConfigurationApply(1));
    try std.testing.expectEqual(
        state_module.McpRuntimeAuthorizationFailureOutcome.pending,
        try runtime.requireOauthReauthorization(.{
            .server_id = "oauth-server",
            .source_fingerprint = @splat(0),
            .reason = .challenge,
            .consent_epoch = 1,
            .token_revision = 1,
            .challenge_scopes = &.{},
            .challenge_scopes_complete = true,
        }),
    );
    try std.testing.expect(runtime.runtime_auth_delivery_pending);
    try std.testing.expectEqual(@as(usize, 0), harness.notifications);
    try std.testing.expect(runtime.failConfigurationApply(1, .preparation));
    try std.testing.expect(!runtime.runtime_auth_delivery_pending);
    try std.testing.expectEqual(@as(usize, 1), harness.notifications);
}

test "Product MCP composition capacity failure is processed and does not starve a replacement" {
    const allocator = std.testing.allocator;
    var limits = test_limits;
    limits.max_servers = 2;
    var servers: [4]configuration.ServerWire = undefined;
    var fingerprints: [4][64]u8 = undefined;
    const ids = [_][]const u8{ "a", "b", "c", "a" };
    for (&servers, 0..) |*server, i| {
        server.* = .{
            .id = ids[i],
            .namespace = ids[i],
            .display_name = ids[i],
            .enabled = true,
            .negotiation = "automatic",
            .timeout_ms = if (i == 3) 2000 else 1000,
            .transport = .{ .kind = "streamable_http", .url = "https://example.test/mcp" },
            .auth = .{ .kind = "none", .oauth = null },
            .connection_approval = null,
            .tools = &.{},
        };
        fingerprints[i] = configuration.connectionFingerprint(server.*);
        server.connection_approval = .{ .fingerprint = &fingerprints[i] };
    }
    const actual: configuration.RegistryWire = .{ .schema_version = configuration.schema_version, .generation = 1, .oauth_operation = null, .servers = servers[0..2] };
    var bytes: [8192]u8 = undefined;
    var preparation = try configuration.prepare(allocator, try configuration.encode(&bytes, actual, limits), true, false, .{}, limits);
    var preparation_owned = true;
    defer if (preparation_owned) preparation.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
    var manifest_owned = true;
    defer if (manifest_owned) manifest.deinit();
    for (manifest.entries) |*entry| entry.task_references = 1;
    const desired: configuration.RegistryWire = .{ .schema_version = configuration.schema_version, .generation = 2, .oauth_operation = null, .servers = servers[2..4] };
    const management = try configuration.ManagementPort.init(allocator, desired, .{ .persistence = .{ .available = true }, .credentials = .{ .available = true }, .limits = limits, .runtime_manifest = &manifest });
    manifest_owned = false;
    var harness = TestHarness{};
    var runtime = Runtime.init(allocator, harness.ports(), .{ .preparation = preparation, .activation = null, .activation_failed = false, .management = management, .admission = .{ .ready = .{ .selection = null, .catalog_generation = null } }, .host_capabilities = .{}, .committed = true });
    preparation_owned = false;
    defer runtime.deinit();
    var step = (try runtime.prepareConfigurationStep(2, .automatic)).?;
    defer step.deinit();
    try std.testing.expectEqualStrings("a", step.target.id());
    try std.testing.expectEqual(.replace, step.target.kind);
    try std.testing.expectEqual(@as(usize, 2), step.member_ids.len);
    const ledger = &runtime.state.management.?.convergence;
    const c = configuration.RuntimeApplyTarget.init("c", servers[2], .add);
    try std.testing.expect(ledger.handled(c));
    try std.testing.expectEqual(.capacity, ledger.results.items[0].outcome);
    var projection_bytes: [8192]u8 = undefined;
    const projection = try std.json.parseFromSlice(std.json.Value, allocator, try testMcpProjection(&runtime, &projection_bytes), .{});
    defer projection.deinit();
    const blocked_server = projection.value.object.get("servers").?.array.items[0].object;
    try std.testing.expectEqualStrings("c", blocked_server.get("id").?.string);
    try std.testing.expectEqualStrings("capacity", blocked_server.get("applyStatus").?.string);
    try std.testing.expectEqual(@as(i64, 1), projection.value.object.get("applyFailureCount").?.integer);
    try std.testing.expect(runtime.takeChanged());
    try std.testing.expect(runtime.failConfigurationApply(2, .preparation));
    try std.testing.expect((try runtime.prepareConfigurationStep(2, .automatic)) == null);
    try std.testing.expectEqual(configuration.RuntimeAlignment.current, runtime.state.management.?.inspect().runtime_alignment);
    for (runtime.state.management.?.runtime_manifest.?.entries) |entry| try std.testing.expectEqual(@as(u32, 1), entry.task_references);
    try std.testing.expect(harness.queued == null);
}

test "Product MCP obsolete add failures clear after disable or delete without another apply" {
    for ([_]bool{ false, true }) |remove| {
        var effects = OauthTestEffects{};
        var harness = TestHarness{};
        var runtime = try effects.coldRuntime(&harness, "consent_required");
        defer runtime.deinit();
        try std.testing.expectEqual(.saved, (try runtime.createHttpServer(1, .{ .display_name = "Unavailable", .url = "https://unavailable.example.test/mcp" })).outcome);
        var step = (try runtime.prepareConfigurationStep(2, .automatic)).?;
        defer step.deinit();
        const id = step.target.id();
        try std.testing.expect(runtime.failConfigurationApply(2, .rejected));
        try std.testing.expectEqual(.failed, runtime.state.configuration_apply_state);
        try std.testing.expectEqual(.current, runtime.state.management.?.inspect().runtime_alignment);
        try std.testing.expect(runtime.state.admission == .ready);
        const outcome = if (remove) try runtime.removeServer(2, id) else try runtime.setServerEnabled(2, .{ .server_id = id, .enabled = false });
        try std.testing.expectEqual(.saved, outcome);
        try std.testing.expectEqual(.idle, runtime.state.configuration_apply_state);
        try std.testing.expect((try runtime.prepareConfigurationStep(3, .retry_all)) == null);
        try std.testing.expectEqual(.idle, runtime.state.configuration_apply_state);
        try std.testing.expect(harness.queued == null);
    }
}

test "Product MCP later apply success preserves another current target failure" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    try std.testing.expectEqual(.saved, (try runtime.createHttpServer(1, .{ .display_name = "First", .url = "https://first.example.test/mcp" })).outcome);
    try std.testing.expectEqual(.saved, (try runtime.createHttpServer(2, .{ .display_name = "Second", .url = "https://second.example.test/mcp" })).outcome);
    var first = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer first.deinit();
    try std.testing.expect(runtime.failConfigurationApply(3, .rejected));
    var second = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer second.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &second.preparation)).?;
    try std.testing.expect(runtime.completeConfigurationApply(3, &second.preparation, &manifest, null, null, false));
    second.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
    try std.testing.expectEqual(.failed, runtime.state.configuration_apply_state);
    const management = &runtime.state.management.?;
    try std.testing.expectEqual(@as(usize, 1), management.runtime_manifest.?.failureCount(management.desiredRegistry(), management.limits, &management.convergence));
}

test "Product MCP rejected replacement settles admission without waiting for catalog refresh" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    try std.testing.expectEqual(.saved, (try runtime.createHttpServer(1, .{ .display_name = "Original", .url = "https://original.example.test/mcp" })).outcome);
    var original = (try runtime.prepareConfigurationStep(2, .automatic)).?;
    defer original.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &original.preparation)).?;
    try std.testing.expect(runtime.completeConfigurationApply(2, &original.preparation, &manifest, null, null, false));
    original.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
    try std.testing.expectEqual(.saved, try runtime.updateHttpConnection(2, .{ .server_id = original.target.id(), .display_name = "Changed", .url = "https://bad.example.test/mcp", .header_names = &.{}, .auth_mode = .none, .negotiation = "automatic", .timeout_ms = 1000 }));
    try std.testing.expectEqual(.pending_restart, runtime.state.admission.blocked);
    var replacement = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer replacement.deinit();
    try std.testing.expectEqual(.replace, replacement.target.kind);
    try std.testing.expect(runtime.failConfigurationApply(3, .rejected));
    try std.testing.expectEqual(.current, runtime.state.management.?.inspect().runtime_alignment);
    try std.testing.expectEqual(.activation_unavailable, runtime.state.admission.blocked);
    try std.testing.expectEqual(.failed, runtime.state.configuration_apply_state);
    try std.testing.expect(harness.queued == null);
}

test "MCP create receipts only expose committed identity and own it across mutations" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    const first = try runtime.createHttpServer(1, .{ .display_name = "First", .url = "https://first.example.test/mcp" });
    try std.testing.expectEqual(.saved, first.outcome);
    const identity = first.server_id.?;
    try std.testing.expectEqualStrings(&identity, runtime.state.management.?.desiredRegistry().?.servers[1].id);
    const stale = try runtime.createHttpServer(1, .{ .display_name = "Stale", .url = "https://stale.example.test/mcp" });
    try std.testing.expectEqual(.stale_generation, stale.outcome);
    try std.testing.expect(stale.server_id == null);
    try std.testing.expectEqual(.saved, try runtime.renameServer(2, .{ .server_id = &identity, .display_name = "Renamed" }));
    try std.testing.expectEqualStrings(&identity, runtime.state.management.?.desiredRegistry().?.servers[1].id);
}

test "MCP process observations reject old attempts and changed sources" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    const created = try runtime.createStdioServer(1, .{ .display_name = "Local", .command = "node" });
    const id = created.server_id.?;
    var records: log.testing.Records = .{ .only = .@"mcp.process_failed" };
    runtime.ports.log_sink = records.sink();
    const server = runtime.state.management.?.desiredRegistry().?.servers[1];
    var observation: configuration.ProcessObservation = .{ .server_id = &id, .source = configuration.runtimeDescriptorFingerprint(server), .attempt = 1, .fact = .pending };
    try std.testing.expect(try runtime.observeProcess(observation));
    observation.fact = .executable_missing;
    try std.testing.expect(try runtime.observeProcess(observation));
    try std.testing.expect(!try runtime.observeProcess(observation));
    observation.attempt = 2;
    observation.fact = .pending;
    try std.testing.expect(try runtime.observeProcess(observation));
    observation.attempt = 1;
    observation.fact = .stdio_closed;
    try std.testing.expect(!try runtime.observeProcess(observation));
    observation.attempt = 2;
    observation.source = @splat(0);
    try std.testing.expect(!try runtime.observeProcess(observation));
    try std.testing.expectEqual(1, records.count);
    try records.expect(0, .@"mcp.process_failed", .@"error", .{ .fact = "executable_missing", .origin = "environment", .mcp_server_id = @as([]const u8, &id) });
    try std.testing.expectEqual(configuration.ProcessFact.pending, runtime.state.process_observations.items[0].fact);
    observation.source = configuration.runtimeDescriptorFingerprint(server);
    try std.testing.expectEqual(.saved, try runtime.updateStdioConnection(2, .{ .server_id = &id, .display_name = "Local", .command = "other-node", .negotiation = "automatic", .timeout_ms = 30000, .auth_mode = .none }));
    try std.testing.expect(!try runtime.observeProcess(observation));
}

test "MCP close timeout stays visible through disable and delete without repeating the warning" {
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try effects.coldRuntime(&harness, "consent_required");
    defer runtime.deinit();
    const created = try runtime.createStdioServer(1, .{ .display_name = "Local", .command = "node" });
    const id = created.server_id.?;
    const server = runtime.state.management.?.desiredRegistry().?.servers[1];
    var observation: configuration.ProcessObservation = .{
        .server_id = &id,
        .source = configuration.runtimeDescriptorFingerprint(server),
        .attempt = 1,
        .fact = .pending,
    };
    try std.testing.expect(try runtime.observeProcess(observation));
    observation.fact = .close_timed_out;
    try std.testing.expect(try runtime.observeProcess(observation));
    try std.testing.expectEqual(@as(u64, 1), runtime.state.close_warning_serial);
    try std.testing.expect(!try runtime.observeProcess(observation));
    try std.testing.expectEqual(.saved, try runtime.setServerEnabled(2, .{ .server_id = &id, .enabled = false }));
    try std.testing.expectEqualStrings(&id, runtime.state.close_warning_server_id.?);
    try std.testing.expectEqual(.saved, try runtime.setServerEnabled(3, .{ .server_id = &id, .enabled = true }));
    try std.testing.expectEqualStrings(&id, runtime.state.close_warning_server_id.?);
    try std.testing.expectEqual(.saved, try runtime.removeServer(4, &id));
    try std.testing.expectEqualStrings(&id, runtime.state.close_warning_server_id.?);
    try std.testing.expectEqual(@as(u64, 1), runtime.state.close_warning_serial);
    var projection_bytes: [8192]u8 = undefined;
    const projection = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, try testMcpProjection(&runtime, &projection_bytes), .{});
    defer projection.deinit();
    const warning = projection.value.object.get("closeWarning").?.object;
    try std.testing.expectEqualStrings(&id, warning.get("serverId").?.string);
    try std.testing.expectEqualStrings("1", warning.get("serial").?.string);
}

/// One approved, loaded member, as an apply leaves it, with no catalog yet.
const ConnectionLossTest = struct {
    harness: TestHarness = .{},
    effects: OauthTestEffects = .{},
    records: log.testing.Records = .{},
    runtime: Runtime = undefined,
    source: [32]u8 = undefined,

    fn init(self: *ConnectionLossTest, transport: []const u8) !void {
        const allocator = std.testing.allocator;
        var wire: configuration.ServerWire = .{
            .id = test_server_id,
            .namespace = "fixture",
            .display_name = "Fixture",
            .enabled = true,
            .negotiation = "automatic",
            .timeout_ms = 1000,
            .transport = if (std.mem.eql(u8, transport, "stdio"))
                .{ .kind = "stdio", .command = "node" }
            else
                .{ .kind = "streamable_http", .url = "https://example.test/mcp" },
            .auth = .{ .kind = "none", .oauth = null },
            .connection_approval = null,
            .tools = &.{},
        };
        const fingerprint = configuration.connectionFingerprint(wire);
        wire.connection_approval = .{ .fingerprint = &fingerprint };
        var servers = [_]configuration.ServerWire{wire};
        const registry: configuration.RegistryWire = .{ .schema_version = configuration.schema_version, .generation = 1, .oauth_operation = null, .servers = &servers };
        var bytes: [8192]u8 = undefined;
        const encoded = try configuration.encode(&bytes, registry, test_limits);
        var initial = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
        var empty = (try configuration.RuntimeManifest.candidate(allocator, &.{ .allocator = allocator, .state = .empty })).?;
        var startup = (try Startup.prepare(allocator, .{
            .preparation = &initial,
            .management = .{
                .persistence = .{ .context = &self.effects, .available = true, .commit_journal_fn = OauthTestEffects.journal, .commit_registry_fn = OauthTestEffects.registry, .clear_journal_fn = OauthTestEffects.clear },
                .credentials = .{ .context = &self.effects, .available = true, .probe_fn = OauthTestEffects.probe, .create_fn = OauthTestEffects.create, .delete_fn = OauthTestEffects.delete },
                .locator_generator = .{ .context = &self.effects, .available = true, .fill_fn = OauthTestEffects.fill },
                .identity_generator = .{ .context = &self.effects, .available = true, .fill_fn = OauthTestEffects.fill },
                .limits = test_limits,
                .runtime_manifest = &empty,
            },
        })).?;
        var ports = self.harness.ports();
        ports.log_sink = self.records.sink();
        self.runtime = startup.takeRuntime(ports);
        errdefer self.runtime.deinit();
        _ = self.runtime.syncInitialHealth();
        var preparation = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
        var installed = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
        try std.testing.expect(try self.runtime.beginConfigurationApply(1));
        try std.testing.expect(self.runtime.completeConfigurationApply(1, &preparation, &installed, null, null, false));
        self.source = configuration.runtimeDescriptorFingerprint(self.runtime.state.management.?.desiredRegistry().?.servers[0]);
        self.records.count = 0;
    }

    fn deinit(self: *ConnectionLossTest) void {
        self.runtime.deinit();
    }

    /// The first catalog after the apply, as the next due refresh gives it.
    fn firstCatalog(self: *ConnectionLossTest) !void {
        try std.testing.expect(try self.runtime.requestRefresh(false));
        try self.refresh(.ready);
        self.harness.now_ms += 10_000;
        self.records.count = 0;
    }

    fn refresh(self: *ConnectionLossTest, state: agent.mcp.catalog.ActivationServerState) !void {
        // A fresh hour-long catalog: no TTL refresh unless a test asks.
        try self.refreshTtl(state, std.time.ms_per_hour);
    }

    fn refreshTtl(self: *ConnectionLossTest, state: agent.mcp.catalog.ActivationServerState, ttl_ms: u64) !void {
        // Another healthy server keeps the refresh itself a success.
        const health = [_]ActivationServer{ testHealth(test_server_id, state), testHealth("mcp-other", .ready) };
        const catalog = [_]agent.McpCatalogServer{testCatalogServer(ttl_ms)};
        try finishTestRefresh(&self.runtime, &self.harness, .{ .activated = try testActivation(&self.harness, &health, &catalog) });
    }

    /// The same configuration applied again, as any apply ends.
    fn reapply(self: *ConnectionLossTest) !void {
        const allocator = std.testing.allocator;
        const registry = self.runtime.state.management.?.desiredRegistry().?;
        var bytes: [8192]u8 = undefined;
        const encoded = try configuration.encode(&bytes, registry, test_limits);
        // The apply takes both.
        var preparation = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
        var installed = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
        try std.testing.expect(try self.runtime.beginConfigurationApply(registry.generation));
        try std.testing.expect(self.runtime.completeConfigurationApply(registry.generation, &preparation, &installed, null, null, false));
    }

    fn loss(self: *ConnectionLossTest) *ConnectionLoss {
        return &self.runtime.state.connection_losses.items[0];
    }

    fn parsedProjection(self: *ConnectionLossTest, bytes: []u8) !std.json.Parsed(std.json.Value) {
        const written = try testMcpProjection(&self.runtime, bytes);
        return std.json.parseFromSlice(std.json.Value, std.testing.allocator, written, .{});
    }

    fn expectStatus(self: *ConnectionLossTest, status: []const u8, recovery: ?[]const u8) !void {
        var bytes: [16 * 1024]u8 = undefined;
        var parsed = try self.parsedProjection(&bytes);
        defer parsed.deinit();
        const value = parsed.value.object.get("servers").?.array.items[0].object;
        try std.testing.expectEqualStrings(status, value.get("runtimeStatus").?.string);
        if (recovery) |phase|
            try std.testing.expectEqualStrings(phase, value.get("connectionRecovery").?.string)
        else
            try std.testing.expect(value.get("connectionRecovery").? == .null);
    }
};

test "a lost connection shows disconnected, keeps admission and reconnects through one refresh" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    try t.expectStatus("ready", null);

    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try t.expectStatus("disconnected", "reconnecting");
    // Admission stays as it was: a blocked admission would strip every Task's
    // MCP tools and Session grants at its next Run.
    try std.testing.expect(t.runtime.state.admission == .ready);
    try std.testing.expect(t.harness.queued != null);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try t.refresh(.ready);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    try t.expectStatus("ready", null);
    try t.records.expect(0, .@"mcp.connection_lost", .warn, .{ .mcp_server_id = test_server_id, .origin = "external_service" });
    try t.records.expect(t.records.count - 1, .@"mcp.connection_restored", .info, .{ .mcp_server_id = test_server_id, .attempts = 0 });
}

test "an unreachable server is retried with backoff, then reconnection stops until the user refreshes" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try t.refresh(.unavailable);
    for (ConnectionLoss.retry_delays_ms, 1..) |delay, attempt| {
        const loss = t.runtime.state.connection_losses.items[0];
        try std.testing.expectEqual(@as(u8, @intCast(attempt)), loss.attempts);
        try std.testing.expectEqual(t.harness.now_ms + delay, loss.next_attempt_ms.?);
        // Nothing refreshes before the attempt is due.
        try std.testing.expect(t.harness.queued == null);
        const armed = t.harness.armed_deadline_ms orelse return error.TestUnexpectedResult;
        try std.testing.expect(armed <= loss.next_attempt_ms.?);
        t.harness.now_ms = loss.next_attempt_ms.?;
        try std.testing.expect(t.runtime.onRefreshTimer());
        try std.testing.expect(t.harness.queued != null);
        try t.expectStatus("disconnected", "reconnecting");
        try t.refresh(.unavailable);
    }
    try std.testing.expectEqual(ConnectionLoss.max_attempts, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try t.expectStatus("disconnected", "stopped");
    // Time passing starts no further attempt.
    for (0..4) |_| {
        t.harness.now_ms += 10 * std.time.ms_per_min;
        _ = t.runtime.onRefreshTimer();
        if (t.harness.queued != null) try t.refresh(.unavailable);
    }
    try std.testing.expectEqual(ConnectionLoss.max_attempts, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try std.testing.expect(t.loss().exhausted);
    try std.testing.expect(t.records.count >= 2);

    // The user's refresh starts reconnection over and proves it.
    t.harness.now_ms += 2_000;
    try std.testing.expect(try t.runtime.requestRefresh(false));
    try t.expectStatus("disconnected", "reconnecting");
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
}

test "reconnection refreshes that each fail their handshake stop at the attempt limit" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    // A server that answers its handshake with something the connector cannot
    // go on from, as an SSO page on a compatible-only endpoint does.
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    var refreshes: usize = 0;
    while (!t.loss().exhausted) : (refreshes += 1) {
        if (refreshes > ConnectionLoss.max_attempts) return error.TestUnexpectedResult;
        if (t.harness.queued == null) {
            t.harness.now_ms = t.loss().next_attempt_ms orelse return error.TestUnexpectedResult;
            try std.testing.expect(t.runtime.onRefreshTimer());
        }
        try std.testing.expect(t.harness.queued != null);
        // The reconnection refresh's own handshake retires the new client and
        // reports again; it belongs to the loss already counting.
        try std.testing.expect(!try t.runtime.observeConnectionLoss(test_server_id, t.source));
        // Another healthy server keeps each refresh a success, so the catalog
        // never pauses on its own.
        try t.refresh(.unavailable);
    }
    try std.testing.expectEqual(@as(usize, ConnectionLoss.max_attempts), refreshes);
    try std.testing.expectEqual(ConnectionLoss.max_attempts, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try std.testing.expectEqual(@as(u8, 0), t.runtime.state.refresh_failures);
    try t.expectStatus("disconnected", "stopped");
    // Nothing reconnects by itself any more.
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expect(!try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expectEqual(ConnectionLoss.max_attempts, t.runtime.refresh_log.counts.starts.get(.connection_lost));
}

test "any later refresh that finds the server ready ends an exhausted loss" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    var attempts: usize = 0;
    while (!t.loss().exhausted) : (attempts += 1) {
        if (attempts >= ConnectionLoss.max_attempts) return error.TestUnexpectedResult;
        if (t.harness.queued == null) {
            t.harness.now_ms = t.loss().next_attempt_ms orelse return error.TestUnexpectedResult;
            try std.testing.expect(t.runtime.onRefreshTimer());
        }
        try t.refresh(.unavailable);
    }
    try t.expectStatus("disconnected", "stopped");
    try std.testing.expectEqual(ConnectionLoss.max_attempts, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    // The server comes back, and the catalog's own refresh reaches it.
    t.harness.now_ms = t.runtime.state.refresh_deadline_ms.?;
    try std.testing.expect(t.runtime.onRefreshTimer());
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.ttl_expired));
    try std.testing.expectEqual(ConnectionLoss.max_attempts, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    try t.expectStatus("ready", null);
}

test "a refresh the catalog makes for itself costs a waiting loss nothing and can end it" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    // The attempt fails on a catalog whose TTL runs out before the next one.
    try t.refreshTtl(.unavailable, 2_000);
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    const due = t.loss().next_attempt_ms.?;
    try std.testing.expect(t.runtime.state.refresh_deadline_ms.? < due);
    t.harness.now_ms = t.runtime.state.refresh_deadline_ms.?;
    try std.testing.expect(t.runtime.onRefreshTimer());
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.ttl_expired));
    // Still down: the catalog's refresh is no attempt.
    try t.refreshTtl(.unavailable, 2_000);
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    try std.testing.expectEqual(due, t.loss().next_attempt_ms.?);
    try t.expectStatus("disconnected", "reconnecting");
    // Its next refresh, still before the attempt, finds the server back.
    try std.testing.expect(t.runtime.state.refresh_deadline_ms.? < due);
    t.harness.now_ms = t.runtime.state.refresh_deadline_ms.?;
    try std.testing.expect(t.runtime.onRefreshTimer());
    try std.testing.expectEqual(2, t.runtime.refresh_log.counts.starts.get(.ttl_expired));
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try t.expectStatus("ready", null);
}

test "a loss waits out a paused catalog and reconnects once an apply lifts the pause" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try t.refresh(.unavailable);
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    t.runtime.pauseRefresh(.consecutive_failures, .unknown);
    try t.expectStatus("disconnected", "stopped");
    // A paused catalog starts nothing, even once the attempt falls due.
    t.harness.now_ms = t.loss().next_attempt_ms.? + 1;
    _ = t.runtime.onRefreshTimer();
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    // An apply lifts the pause, and reconnection carries on with its count.
    try t.reapply();
    try std.testing.expect(!t.runtime.state.refresh_paused);
    try std.testing.expect(t.harness.queued != null);
    try std.testing.expectEqual(2, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    try t.expectStatus("disconnected", "reconnecting");
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
}

test "an attempt whose refresh cannot be queued keeps its due time and is tried again" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try t.refresh(.unavailable);
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    const due = t.loss().next_attempt_ms.?;

    // The attempt falls due while no refresh can be queued.
    const preparation = t.runtime.state.preparation.state;
    t.runtime.state.preparation.state = .{ .unavailable = .read_failed };
    t.harness.now_ms = due;
    _ = t.runtime.onRefreshTimer();
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    // The attempt is still owed: same count, same due time, and the timer
    // comes back for it no sooner than the refresh floor.
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    try std.testing.expectEqual(due, t.loss().next_attempt_ms.?);
    try std.testing.expect(t.loss().recovery_generation == null);
    try t.expectStatus("disconnected", "reconnecting");
    const floor = t.runtime.state.refresh_not_before_ms.?;
    try std.testing.expect(floor > t.harness.now_ms);
    const armed = t.harness.armed_deadline_ms orelse return error.TestUnexpectedResult;
    try std.testing.expect(armed >= floor);
    // Still blocked when the timer comes back: still owed, never sooner.
    t.harness.now_ms = armed;
    _ = t.runtime.onRefreshTimer();
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    try std.testing.expectEqual(due, t.loss().next_attempt_ms.?);
    try std.testing.expect(t.harness.armed_deadline_ms.? > t.harness.now_ms);

    // Once a refresh can be queued, the timer makes the attempt.
    t.runtime.state.preparation.state = preparation;
    t.harness.now_ms = t.harness.armed_deadline_ms.?;
    try std.testing.expect(t.runtime.onRefreshTimer());
    try std.testing.expect(t.harness.queued != null);
    try std.testing.expectEqual(2, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try std.testing.expect(t.loss().next_attempt_ms == null);
    try t.refresh(.unavailable);
    try std.testing.expectEqual(@as(u8, 2), t.loss().attempts);
    try std.testing.expectEqual(t.harness.now_ms + ConnectionLoss.retry_delays_ms[1], t.loss().next_attempt_ms.?);
}

test "a ready server whose catalog is already stale has not reconnected" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try t.firstCatalog();
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    // Connected, but with no fresh catalog its tools are not usable yet.
    try t.refreshTtl(.ready, 0);
    try std.testing.expectEqual(@as(usize, 1), t.runtime.state.connection_losses.items.len);
    try std.testing.expectEqual(@as(u8, 1), t.loss().attempts);
    try t.expectStatus("disconnected", "reconnecting");
}

test "disabling, removing or editing a member ends its loss and its reconnection" {
    const Change = enum { disable, remove, edit };
    for ([_]Change{ .disable, .remove, .edit }) |change| {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer t.deinit();
        try t.firstCatalog();
        try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
        try t.refresh(.unavailable);
        const due = t.loss().next_attempt_ms.?;
        const generation = t.runtime.state.management.?.desiredRegistry().?.generation;
        try std.testing.expectEqual(configuration.ManagementOutcome.saved, switch (change) {
            .disable => try t.runtime.setServerEnabled(generation, .{ .server_id = test_server_id, .enabled = false }),
            .remove => try t.runtime.removeServer(generation, test_server_id),
            .edit => try t.runtime.updateHttpConnection(generation, .{ .server_id = test_server_id, .display_name = "Fixture", .negotiation = "automatic", .timeout_ms = 2000, .url = "https://example.test/mcp", .auth_mode = .none }),
        });
        // The Runtime still serves the old member until an apply, perhaps for
        // a Run in progress, but nothing is left to reconnect.
        try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
        try std.testing.expect(!try t.runtime.observeConnectionLoss(test_server_id, t.source));
        t.harness.now_ms = due;
        _ = t.runtime.onRefreshTimer();
        try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    }
}

test "a loss during a running refresh waits for a refresh that started after it" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try std.testing.expect(try t.runtime.requestRefresh(false));
    // The running refresh may have opened its connections before the loss.
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 1), t.runtime.state.connection_losses.items.len);
    try std.testing.expectEqual(@as(u8, 0), t.runtime.state.connection_losses.items[0].attempts);
    try std.testing.expect(t.runtime.state.refresh_pending == .connection_lost or t.harness.queued != null);
    t.harness.now_ms = t.harness.armed_deadline_ms orelse t.harness.now_ms;
    _ = t.runtime.onRefreshTimer();
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
}

test "a loss names only the member the Runtime holds at that source" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer t.deinit();
    try std.testing.expect(!try t.runtime.observeConnectionLoss("mcp-unknown", t.source));
    var other: [32]u8 = t.source;
    other[0] ^= 1;
    try std.testing.expect(!try t.runtime.observeConnectionLoss(test_server_id, other));
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    t.runtime.beginShutdown();
    try std.testing.expect(!try t.runtime.observeConnectionLoss(test_server_id, t.source));
}

// What a server's row says to the person in each state the harness can
// reach: its status and the reason code Product writes (PR 5, S11), which
// the Renderer words in the person's language. Before PR 5 Product wrote an
// English sentence here.
test "Product ownership: what a server's diagnostic says in each state (S11 table)" {
    const Setup = enum { not_observed, ready, unreachable_server, executable_missing, invalid_catalog, uncertain, schedule_failed, paused, catalog_aged, lost, lost_after_stdio_closed };
    const rows = [_]struct { setup: Setup, status: []const u8, diagnostic: ?[]const u8 }{
        .{ .setup = .not_observed, .status = "not_loaded", .diagnostic = "catalog_not_observed" },
        .{ .setup = .ready, .status = "ready", .diagnostic = null },
        .{ .setup = .unreachable_server, .status = "unreachable", .diagnostic = "server_unavailable" },
        .{ .setup = .executable_missing, .status = "unreachable", .diagnostic = "executable_missing" },
        .{ .setup = .invalid_catalog, .status = "invalid_catalog", .diagnostic = "configuration_or_catalog_invalid" },
        .{ .setup = .uncertain, .status = "not_loaded", .diagnostic = "runtime_outcome_unknown" },
        .{ .setup = .schedule_failed, .status = "ready", .diagnostic = "refresh_not_scheduled" },
        .{ .setup = .paused, .status = "ready", .diagnostic = "refresh_paused" },
        // The server's own catalog outlived its time: not loaded, unobserved.
        .{ .setup = .catalog_aged, .status = "not_loaded", .diagnostic = "catalog_not_observed" },
        .{ .setup = .lost, .status = "disconnected", .diagnostic = null },
        .{ .setup = .lost_after_stdio_closed, .status = "disconnected", .diagnostic = "process_stdio_closed" },
    };
    const fixture = try std.json.parseFromSlice([]const []const u8, std.testing.allocator, @import("mcp_diagnostic_fixture").mcp_diagnostics, .{});
    defer fixture.deinit();
    for (rows) |row| {
        errdefer std.debug.print("diagnostic row {s}\n", .{@tagName(row.setup)});
        var t: ConnectionLossTest = .{};
        try t.init("stdio");
        defer t.deinit();
        var observation: configuration.ProcessObservation = .{ .server_id = test_server_id, .source = t.source, .attempt = 1, .fact = .spawned };
        switch (row.setup) {
            .not_observed => {},
            .unreachable_server => {
                try std.testing.expect(try t.runtime.requestRefresh(false));
                try t.refresh(.unavailable);
            },
            .executable_missing => {
                observation.fact = .pending;
                try std.testing.expect(try t.runtime.observeProcess(observation));
                observation.fact = .executable_missing;
                try std.testing.expect(try t.runtime.observeProcess(observation));
                try std.testing.expect(try t.runtime.requestRefresh(false));
                try t.refresh(.unavailable);
            },
            .invalid_catalog => {
                try std.testing.expect(try t.runtime.requestRefresh(false));
                try t.refresh(.degraded);
            },
            .lost_after_stdio_closed => {
                observation.fact = .pending;
                try std.testing.expect(try t.runtime.observeProcess(observation));
                observation.fact = .spawned;
                try std.testing.expect(try t.runtime.observeProcess(observation));
                try t.firstCatalog();
            },
            else => try t.firstCatalog(),
        }
        switch (row.setup) {
            .uncertain => t.runtime.state.runtime_uncertain = true,
            .schedule_failed => t.runtime.state.refresh_schedule_failed = true,
            .paused => t.runtime.state.refresh_paused = true,
            .catalog_aged => t.harness.now_ms += 2 * std.time.ms_per_hour,
            .lost => try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source)),
            .lost_after_stdio_closed => {
                observation.fact = .stdio_closed;
                try std.testing.expect(try t.runtime.observeProcess(observation));
                try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
            },
            else => {},
        }
        var bytes: [16 * 1024]u8 = undefined;
        var parsed = try t.parsedProjection(&bytes);
        defer parsed.deinit();
        const server = parsed.value.object.get("servers").?.array.items[0].object;
        try std.testing.expectEqualStrings(row.status, server.get("runtimeStatus").?.string);
        const written = server.get("diagnostic").?;
        if (row.diagnostic) |code| {
            try std.testing.expectEqualStrings(code, written.string);
            // A code the Renderer's contract and wording are tested against.
            for (fixture.value) |listed| {
                if (std.mem.eql(u8, listed, written.string)) break;
            } else return error.DiagnosticNotInFixture;
        } else try std.testing.expect(written == .null);
        // A loss's reconnecting refresh ends before the harness does.
        if (row.setup == .lost or row.setup == .lost_after_stdio_closed) try t.refresh(.ready);
    }
}

// The codes Product can write are exactly the ones the Renderer's contract
// lists and words, in the same order: the fixture both ends test against.
test "Product ownership: every MCP diagnostic code is the shared fixture's (S11)" {
    const fixture = try std.json.parseFromSlice([]const []const u8, std.testing.allocator, @import("mcp_diagnostic_fixture").mcp_diagnostics, .{});
    defer fixture.deinit();
    const codes = std.meta.fieldNames(view.Diagnostic);
    try std.testing.expectEqual(codes.len, fixture.value.len);
    for (codes, fixture.value) |code, listed| try std.testing.expectEqualStrings(code, listed);
}

// What a finished connection test says, from the Host's facts, with the
// mapping a server row uses: a process fact names the STDIO cause, 401 and
// 403 are a refusal of access, any other failure is a server that could not
// be used. The test is a fact of its own: the row keeps its status and
// diagnostic, and a test does not stand in for recovery.
test "a connection test's result is worded by the row's reason codes and leaves the row alone" {
    const rows = [_]struct { result: state_module.McpConnectionTestResult, status: []const u8, diagnostic: ?[]const u8, http_status: ?i64, tools: i64, issues: i64 }{
        .{ .result = .{ .connected = .{ .tool_count = 1, .issue_count = 1 } }, .status = "connected", .diagnostic = null, .http_status = null, .tools = 1, .issues = 1 },
        .{ .result = .{ .failed = .{} }, .status = "failed", .diagnostic = "server_unavailable", .http_status = null, .tools = 0, .issues = 0 },
        .{ .result = .{ .failed = .{ .http_status = 503 } }, .status = "failed", .diagnostic = "server_unavailable", .http_status = 503, .tools = 0, .issues = 0 },
        .{ .result = .{ .failed = .{ .http_status = 401 } }, .status = "failed", .diagnostic = "server_access_denied", .http_status = 401, .tools = 0, .issues = 0 },
        .{ .result = .{ .failed = .{ .http_status = 403 } }, .status = "failed", .diagnostic = "server_access_denied", .http_status = 403, .tools = 0, .issues = 0 },
        .{ .result = .{ .failed = .{ .process = .stdio_closed } }, .status = "failed", .diagnostic = "process_stdio_closed", .http_status = null, .tools = 0, .issues = 0 },
        .{ .result = .{ .failed = .{ .process = .spawned } }, .status = "failed", .diagnostic = "process_handshake_incomplete", .http_status = null, .tools = 0, .issues = 0 },
        .{ .result = .{ .failed = .{ .process = .executable_missing } }, .status = "failed", .diagnostic = "executable_missing", .http_status = null, .tools = 0, .issues = 0 },
        // A process that never reported anything says nothing of the cause.
        .{ .result = .{ .failed = .{ .process = .pending } }, .status = "failed", .diagnostic = "server_unavailable", .http_status = null, .tools = 0, .issues = 0 },
        .{ .result = .unavailable, .status = "unavailable", .diagnostic = null, .http_status = null, .tools = 0, .issues = 0 },
    };
    for (rows) |row| {
        errdefer std.debug.print("connection test row {s}\n", .{row.status});
        var t: ConnectionLossTest = .{};
        try t.init("stdio");
        defer t.deinit();
        try t.firstCatalog();
        try t.expectStatus("ready", null);
        try std.testing.expect(try t.runtime.beginConnectionTest(test_server_id));
        try std.testing.expect(t.runtime.completeConnectionTest(test_server_id, row.result));
        // A second completion of the same test is not a second result.
        try std.testing.expect(!t.runtime.completeConnectionTest(test_server_id, .unavailable));
        var bytes: [16 * 1024]u8 = undefined;
        var parsed = try t.parsedProjection(&bytes);
        defer parsed.deinit();
        const server = parsed.value.object.get("servers").?.array.items[0].object;
        try std.testing.expectEqualStrings("ready", server.get("runtimeStatus").?.string);
        try std.testing.expect(server.get("diagnostic").? == .null);
        try std.testing.expectEqual(@as(usize, 0), t.runtime.state.process_observations.items.len);
        const connection_test = server.get("connectionTest").?.object;
        try std.testing.expectEqualStrings(row.status, connection_test.get("status").?.string);
        try std.testing.expectEqual(row.tools, connection_test.get("toolCount").?.integer);
        try std.testing.expectEqual(row.issues, connection_test.get("issueCount").?.integer);
        if (row.diagnostic) |code|
            try std.testing.expectEqualStrings(code, connection_test.get("diagnostic").?.string)
        else
            try std.testing.expect(connection_test.get("diagnostic").? == .null);
        if (row.http_status) |status|
            try std.testing.expectEqual(status, connection_test.get("httpStatus").?.integer)
        else
            try std.testing.expect(connection_test.get("httpStatus").? == .null);
    }
}

test "a STDIO crash shows the process cause on the lost connection and refreshes once" {
    var t: ConnectionLossTest = .{};
    try t.init("stdio");
    defer t.deinit();
    var observation: configuration.ProcessObservation = .{ .server_id = test_server_id, .source = t.source, .attempt = 1, .fact = .pending };
    try std.testing.expect(try t.runtime.observeProcess(observation));
    observation.fact = .spawned;
    try std.testing.expect(try t.runtime.observeProcess(observation));
    try t.firstCatalog();
    try t.expectStatus("ready", null);

    // The Application delivers the process fact first, then the loss the
    // same crash caused. A process fact never refreshes by itself.
    observation.fact = .stdio_closed;
    try std.testing.expect(try t.runtime.observeProcess(observation));
    try std.testing.expect(t.harness.queued == null);
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try t.expectStatus("disconnected", "reconnecting");
    var bytes: [16 * 1024]u8 = undefined;
    {
        var parsed = try t.parsedProjection(&bytes);
        defer parsed.deinit();
        const diagnostic = parsed.value.object.get("servers").?.array.items[0].object.get("diagnostic").?.string;
        try std.testing.expectEqualStrings("process_stdio_closed", diagnostic);
    }
    // The replacement process starts and the refresh proves the connection.
    observation.fact = .spawned;
    try std.testing.expect(try t.runtime.observeProcess(observation));
    try t.refresh(.ready);
    try std.testing.expectEqual(1, t.runtime.refresh_log.counts.starts.get(.connection_lost));
    try t.expectStatus("ready", null);
}

/// A Task whose Session holds `alpha/echo` and `beta/echo`, against what a
/// Task created now would receive. Both servers are applied; the user may
/// change what the desired registry says afterwards.
const TaskPlanTest = struct {
    harness: TestHarness = .{},
    effects: OauthTestEffects = .{},
    runtime: Runtime = undefined,
    held: [32]u8 = undefined,

    const a_id = "mcp-0123456789abcdefabcd";
    const b_id = "mcp-fedcba9876543210fedc";
    const task_id: u64 = 7;
    const a_echo: agent.McpActivationTool = .{ .server_id = a_id, .name = "echo" };
    const b_echo: agent.McpActivationTool = .{ .server_id = b_id, .name = "echo" };
    const b_more: agent.McpActivationTool = .{ .server_id = b_id, .name = "more" };

    fn server(id: []const u8, namespace: []const u8, url: []const u8, tools: []const []const u8) configuration.ServerWire {
        return .{
            .id = id,
            .namespace = namespace,
            .display_name = namespace,
            .enabled = true,
            .negotiation = "automatic",
            .timeout_ms = 1000,
            .transport = .{ .kind = "streamable_http", .url = url },
            .auth = .{ .kind = "none", .oauth = null },
            .connection_approval = null,
            .tools = tools,
        };
    }

    fn init(self: *TaskPlanTest) !void {
        const allocator = std.testing.allocator;
        var servers = [_]configuration.ServerWire{
            server(a_id, "alpha", "https://alpha.example.test/mcp", &.{"echo"}),
            server(b_id, "beta", "https://beta.example.test/mcp", &.{ "echo", "more" }),
        };
        const a_approval = configuration.connectionFingerprint(servers[0]);
        const b_approval = configuration.connectionFingerprint(servers[1]);
        servers[0].connection_approval = .{ .fingerprint = &a_approval };
        servers[1].connection_approval = .{ .fingerprint = &b_approval };
        const registry: configuration.RegistryWire = .{ .schema_version = configuration.schema_version, .generation = 1, .oauth_operation = null, .servers = &servers };
        var bytes: [8192]u8 = undefined;
        const encoded = try configuration.encode(&bytes, registry, test_limits);
        var initial = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
        var empty = (try configuration.RuntimeManifest.candidate(allocator, &.{ .allocator = allocator, .state = .empty })).?;
        var startup = (try Startup.prepare(allocator, .{
            .preparation = &initial,
            .management = .{
                .persistence = .{ .context = &self.effects, .available = true, .commit_journal_fn = OauthTestEffects.journal, .commit_registry_fn = OauthTestEffects.registry, .clear_journal_fn = OauthTestEffects.clear },
                .credentials = .{ .context = &self.effects, .available = true, .probe_fn = OauthTestEffects.probe, .create_fn = OauthTestEffects.create, .delete_fn = OauthTestEffects.delete },
                .locator_generator = .{ .context = &self.effects, .available = true, .fill_fn = OauthTestEffects.fill },
                .identity_generator = .{ .context = &self.effects, .available = true, .fill_fn = OauthTestEffects.fill },
                .limits = test_limits,
                .runtime_manifest = &empty,
            },
        })).?;
        self.runtime = startup.takeRuntime(self.harness.ports());
        errdefer self.runtime.deinit();
        _ = self.runtime.syncInitialHealth();
        var preparation = try configuration.prepare(allocator, encoded, true, false, .{}, test_limits);
        var installed = (try configuration.RuntimeManifest.candidate(allocator, &preparation)).?;
        try std.testing.expect(try self.runtime.beginConfigurationApply(1));
        try std.testing.expect(self.runtime.completeConfigurationApply(1, &preparation, &installed, null, null, false));

        const selection = try agent.mcp.catalog.selectionFromWire(allocator, .{ .owner_id = 1, .generation = 1, .selectors = &.{}, .published_tools = &.{ a_echo, b_echo } });
        defer selection.deinit();
        self.held = try state_module.mcpMembershipDigest(allocator, selection, self.applied());
        self.runtime.installTaskReference(task_id, try self.runtime.prepareTaskReference(task_id, selection));
    }

    fn deinit(self: *TaskPlanTest) void {
        self.runtime.deinit();
    }

    fn applied(self: *TaskPlanTest) []const configuration.ServerWire {
        return self.runtime.state.preparation.registry.?.value.servers;
    }

    fn generation(self: *TaskPlanTest) u64 {
        return self.runtime.state.management.?.desiredRegistry().?.generation;
    }

    /// The plan when a Task created now would receive `tools`, or nothing
    /// at all while MCP admission is unavailable.
    fn plan(self: *TaskPlanTest, tools: ?[]const agent.McpActivationTool, digest: ?*[32]u8) !Runtime.TaskPlan {
        const allocator = std.testing.allocator;
        const selection = if (tools) |value| try agent.mcp.catalog.selectionFromWire(allocator, .{ .owner_id = 1, .generation = 2, .selectors = &.{}, .published_tools = value }) else null;
        defer if (selection) |value| value.deinit();
        const target_digest = try state_module.mcpMembershipDigest(allocator, selection, self.applied());
        if (digest) |out| out.* = target_digest;
        return self.runtime.taskPlan(task_id, .{ .available = tools != null, .selection = selection, .digest = target_digest });
    }
};

test "a Task's Session keeps a member the user still configures while its server cannot be reached" {
    // Reverting the fix (a Session that follows what a Task created now
    // would receive) fails here: the first narrowed plan would move off the
    // held digest and count the missing tool as removed.
    var t: TaskPlanTest = .{};
    try t.init();
    defer t.deinit();

    // Nothing changed: no replacement.
    var plan = try t.plan(&.{ TaskPlanTest.a_echo, TaskPlanTest.b_echo }, null);
    try std.testing.expectEqualSlices(u8, &t.held, &plan.digest);
    try std.testing.expect(!plan.removes);
    try std.testing.expectEqual(@as(usize, 0), plan.carried);

    // A Task created now would lack alpha: its server failed a refresh, its
    // catalog expired, or its OAuth grant is being renewed. The Session's
    // membership is unchanged, so its next Run makes no call and AgentCore
    // leaves alpha's tool out until the server is back.
    plan = try t.plan(&.{TaskPlanTest.b_echo}, null);
    try std.testing.expectEqualSlices(u8, &t.held, &plan.digest);
    try std.testing.expect(!plan.removes);
    try std.testing.expectEqual(@as(usize, 1), plan.carried);

    // MCP admission is unavailable altogether: every held member stays.
    plan = try t.plan(null, null);
    try std.testing.expectEqualSlices(u8, &t.held, &plan.digest);
    try std.testing.expect(!plan.removes);
    try std.testing.expectEqual(@as(usize, 2), plan.carried);

    // A tool joins while alpha is away. The Session takes the target at
    // once, which lets alpha go for now; that is no removal, since AgentCore
    // would leave its tool out anyway.
    var target: [32]u8 = undefined;
    plan = try t.plan(&.{ TaskPlanTest.b_echo, TaskPlanTest.b_more }, &target);
    try std.testing.expect(!std.mem.eql(u8, &t.held, &plan.digest));
    try std.testing.expect(!plan.removes);
    try std.testing.expectEqual(@as(usize, 1), plan.carried);
}

test "a Task's Session drops a member the user removed while its server cannot be reached" {
    // Reverting the fix keeps this passing: it pins that carrying never
    // holds back what the user removed (#477).
    const Change = enum { disable, uncheck, delete, edit };
    for ([_]Change{ .disable, .uncheck, .delete, .edit }) |change| {
        var t: TaskPlanTest = .{};
        try t.init();
        defer t.deinit();
        const generation = t.generation();
        try std.testing.expectEqual(configuration.ManagementOutcome.saved, switch (change) {
            .disable => try t.runtime.setServerEnabled(generation, .{ .server_id = TaskPlanTest.a_id, .enabled = false }),
            .uncheck => try t.runtime.setAllowedTools(generation, .{ .server_id = TaskPlanTest.a_id, .tools = &.{} }),
            .delete => try t.runtime.removeServer(generation, TaskPlanTest.a_id),
            .edit => try t.runtime.updateHttpConnection(generation, .{ .server_id = TaskPlanTest.a_id, .display_name = "alpha", .negotiation = "automatic", .timeout_ms = 1000, .url = "https://alpha.example.test/v2/mcp", .auth_mode = .none }),
        });
        // Whether or not alpha can be reached, the Session takes the target
        // before the Run, and that removes something.
        var target: [32]u8 = undefined;
        const plan = try t.plan(&.{TaskPlanTest.b_echo}, &target);
        try std.testing.expectEqualSlices(u8, &target, &plan.digest);
        try std.testing.expect(plan.removes);
        try std.testing.expectEqual(@as(usize, 0), plan.carried);
    }
}

test "a Task's Session takes the target while the registry cannot say what the user configures" {
    // Reverting the fix keeps this passing: an unknown registry outcome
    // narrows as before.
    var t: TaskPlanTest = .{};
    try t.init();
    defer t.deinit();
    t.effects.registry_effect = .outcome_unknown;
    _ = try t.runtime.setServerEnabled(t.generation(), .{ .server_id = TaskPlanTest.b_id, .enabled = false });
    try std.testing.expect(t.runtime.state.management.?.inspect().health != .ready);
    var target: [32]u8 = undefined;
    const plan = try t.plan(&.{TaskPlanTest.b_echo}, &target);
    try std.testing.expectEqualSlices(u8, &target, &plan.digest);
    try std.testing.expect(plan.removes);
    try std.testing.expectEqual(@as(usize, 0), plan.carried);
}

test "a Run keeps loaded only the members it could load when it started" {
    // Reverting the fix (every member an in-flight reference holds counts)
    // fails here: the second Run keeps the member it cannot load, and
    // convergence never unloads it while the Task keeps running.
    var effects = OauthTestEffects{};
    var harness = TestHarness{};
    var runtime = try testGrantedOauthRuntime(&effects, &harness, true, 90_000);
    defer runtime.deinit();
    var step = (try runtime.prepareConfigurationStep(3, .automatic)).?;
    defer step.deinit();
    var manifest = (try configuration.RuntimeManifest.candidate(std.testing.allocator, &step.preparation)).?;
    try std.testing.expect(runtime.completeConfigurationApply(3, &step.preparation, &manifest, null, null, false));
    step.preparation = .{ .allocator = std.testing.allocator, .state = .empty };
    try std.testing.expectEqual(.saved, try runtime.setAllowedTools(3, .{ .server_id = "oauth", .tools = &.{"echo"} }));
    const selection = try agent.mcp.catalog.selectionFromWire(std.testing.allocator, .{ .owner_id = 1, .generation = 1, .selectors = &.{}, .published_tools = &.{.{ .server_id = "oauth", .name = "echo" }} });
    defer selection.deinit();
    runtime.installTaskReference(7, try runtime.prepareTaskReference(7, selection));
    const Expect = struct {
        fn held(rt: *Runtime, count: u32) !void {
            try std.testing.expectEqual(count, rt.state.management.?.runtime_manifest.?.entries[0].task_references);
        }
        fn generation(rt: *Runtime) u64 {
            return rt.state.management.?.desiredRegistry().?.generation;
        }
        fn idle(_: *const anyopaque, _: u64) bool {
            return false;
        }
    };
    try Expect.held(&runtime, 0);

    // A Run starts while the member can be loaded. The server then refuses
    // its grant: the Run still holds the member until it ends.
    runtime.markTaskRunStarting(7);
    try Expect.held(&runtime, 1);
    const source = configuration.runtimeDescriptorFingerprint(runtime.state.management.?.desiredRegistry().?.servers[0]);
    try std.testing.expectEqual(.applied, try runtime.requireOauthReauthorization(.{ .server_id = "oauth", .source_fingerprint = source, .reason = .challenge, .consent_epoch = 1, .token_revision = 1, .challenge_scopes = &.{}, .challenge_scopes_complete = false }));
    try std.testing.expectEqualStrings("reauth_required", runtime.state.management.?.desiredRegistry().?.servers[0].auth.oauth.?.status);
    try Expect.held(&runtime, 1);
    try std.testing.expect((try runtime.prepareConfigurationStep(Expect.generation(&runtime), .automatic)) == null);

    // The Run ends. The Task's Session still carries the member, which the
    // user still configures. The next Run starts while it cannot be loaded:
    // AgentCore leaves its tool out of that Run, so it keeps nothing loaded
    // and convergence removes the member.
    try std.testing.expect(runtime.syncTaskRuns(.{ .context = &harness, .running_fn = Expect.idle }));
    try Expect.held(&runtime, 0);
    runtime.markTaskRunStarting(7);
    try std.testing.expect(runtime.state.task_references.items[0].in_flight);
    try Expect.held(&runtime, 0);
    var removal = (try runtime.prepareConfigurationStep(Expect.generation(&runtime), .automatic)).?;
    defer removal.deinit();
    try std.testing.expectEqual(.remove, removal.target.kind);
}

fn shutdownTestRuntime(runtime: *Runtime) void {
    if (runtime.refresh_job) |job| {
        if (job.state.load(.acquire) == .running) {
            job.outcome = .empty;
            job.state.store(.completed, .release);
        }
    }
    runtime.beginShutdown();
    runtime.finishShutdownAfterExecutorJoin();
    runtime.deinit();
}

fn testServerSource(runtime: *const Runtime, index: usize) ![32]u8 {
    const management = if (runtime.state.management) |*value| value else return error.TestUnexpectedResult;
    const desired = management.desiredRegistry() orelse return error.TestUnexpectedResult;
    if (index >= desired.servers.len) return error.TestUnexpectedResult;
    return configuration.runtimeDescriptorFingerprint(desired.servers[index]);
}

fn testDesiredGeneration(runtime: *const Runtime) !u64 {
    const management = if (runtime.state.management) |*value| value else return error.TestUnexpectedResult;
    const desired = management.desiredRegistry() orelse return error.TestUnexpectedResult;
    return desired.generation;
}

fn finishQueuedTestRefresh(runtime: *Runtime, harness: *TestHarness, outcome: agent.McpActivationOutcome) !void {
    if (harness.queued == null) return error.TestUnexpectedResult;
    try finishTestRefresh(runtime, harness, outcome);
}

fn exhaustConnectionLossForTest(t: *ConnectionLossTest) !void {
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    var attempts: usize = 0;
    while (!t.loss().exhausted) : (attempts += 1) {
        if (attempts >= ConnectionLoss.max_attempts) return error.TestUnexpectedResult;
        if (t.harness.queued == null) {
            t.harness.now_ms = t.loss().next_attempt_ms orelse return error.TestUnexpectedResult;
            try std.testing.expect(t.runtime.onRefreshTimer());
        }
        if (t.harness.queued == null) return error.TestUnexpectedResult;
        try t.refresh(.unavailable);
    }
}

fn twoServerOauthRuntime(effects: *OauthTestEffects, harness: *TestHarness, oauth_status: []const u8) !struct { runtime: Runtime, broken_id: []const u8, oauth_id: []const u8 } {
    const broken_id = "mcp-11111111111111111111";
    const oauth_id = "mcp-22222222222222222222";
    var broken: configuration.ServerWire = .{
        .id = broken_id,
        .namespace = "broken",
        .display_name = "Broken",
        .enabled = true,
        .negotiation = "automatic",
        .timeout_ms = 1_000,
        .transport = .{ .kind = "streamable_http", .url = "https://broken.example.test/mcp" },
        .auth = .{ .kind = "none", .oauth = null },
        .connection_approval = null,
        .tools = &.{},
    };
    const broken_fp = configuration.connectionFingerprint(broken);
    broken.connection_approval = .{ .fingerprint = &broken_fp };
    const dynamic = std.mem.eql(u8, oauth_status, "client_registration_required");
    var oauth_srv: configuration.ServerWire = .{
        .id = oauth_id,
        .namespace = "oauth",
        .display_name = "OAuth",
        .enabled = true,
        .negotiation = "automatic",
        .timeout_ms = 1_000,
        .transport = .{ .kind = "streamable_http", .url = "https://mcp.example.test/mcp" },
        .auth = .{ .kind = "oauth", .oauth = .{
            .status = oauth_status,
            .registration = .{
                .kind = if (dynamic) "dynamic_registration" else "pre_registered",
                .issuer = null,
                .client_id = if (dynamic) null else "client",
                .token_endpoint_auth_method = if (dynamic) null else "none",
                .client_credential_revision = if (dynamic) 0 else 1,
                .client_secret_ref = null,
            },
            .consent = null,
            .grant = null,
        } },
        .connection_approval = null,
        .tools = &.{},
    };
    const oauth_fp = configuration.connectionFingerprint(oauth_srv);
    oauth_srv.connection_approval = .{ .fingerprint = &oauth_fp };
    var servers = [_]configuration.ServerWire{ broken, oauth_srv };
    const initial: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &servers,
    };
    var buffer: [8192]u8 = undefined;
    const encoded = try configuration.encode(&buffer, initial, test_limits);
    return .{
        .runtime = try effects.restoredRuntime(harness, encoded),
        .broken_id = broken_id,
        .oauth_id = oauth_id,
    };
}

test "retryExhaustedConnections skips during active OAuth authorization so registration and code exchange succeed" {
    var effects: OauthTestEffects = .{};
    var harness: TestHarness = .{ .now_ms = 10_000 };
    var setup = try twoServerOauthRuntime(&effects, &harness, "client_registration_required");
    var runtime = &setup.runtime;
    defer shutdownTestRuntime(runtime);
    const broken_id = setup.broken_id;
    const oauth_id = setup.oauth_id;
    const broken_source = try testServerSource(runtime, 0);

    // Exhaust a connection loss on the loaded HTTP server while catalog stays unpaused.
    try std.testing.expect(try runtime.observeConnectionLoss(broken_id, broken_source));
    var attempts: usize = 0;
    while (!runtime.state.connection_losses.items[0].exhausted) : (attempts += 1) {
        if (attempts >= ConnectionLoss.max_attempts) return error.TestUnexpectedResult;
        if (harness.queued == null) {
            harness.now_ms = runtime.state.connection_losses.items[0].next_attempt_ms orelse return error.TestUnexpectedResult;
            try std.testing.expect(runtime.onRefreshTimer());
        }
        const health = [_]ActivationServer{ testHealth(broken_id, .unavailable), testHealth("mcp-other", .ready) };
        const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
        try finishQueuedTestRefresh(runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
    }
    const starts_before = runtime.refresh_log.counts.starts.get(.connection_lost);

    // Begin OAuth authorization on the OAuth server, then advance past cooldown.
    var start = (try runtime.beginAuthorization(1, oauth_id, "oauth-login-1")) orelse return error.TestUnexpectedResult;
    defer start.deinit();
    try std.testing.expect(runtime.advanceAuthorization("oauth-login-1", .awaiting_consent));
    harness.now_ms += ConnectionLoss.cooldownDelayMs(0) + 1_000;

    // Foreground/message retry must NOT start a refresh while login is in flight.
    try std.testing.expect(!runtime.retryExhaustedConnections());
    try std.testing.expect(harness.queued == null);
    try std.testing.expectEqual(starts_before, runtime.refresh_log.counts.starts.get(.connection_lost));

    // Dynamic registration succeeds (not .rejected).
    const reg = try runtime.beginOauthDynamicRegistration(.{
        .server_id = oauth_id,
        .resource = "https://mcp.example.test/mcp",
        .issuer = "https://issuer.example.test",
        .scopes = &.{"read"},
        .redirect_uri = "http://127.0.0.1:43123/auth/callback",
    });
    try std.testing.expect(reg == .started);
    try std.testing.expect(runtime.advanceAuthorization("oauth-login-1", .registering));
    try std.testing.expect(!runtime.retryExhaustedConnections());
    try std.testing.expectEqual(.saved, try runtime.completeOauthDynamicRegistration(.{
        .operation_id = reg.started.id,
        .server_id = oauth_id,
        .client_id = "client-1",
        .token_endpoint_auth_method = "none",
        .client_secret = null,
    }));

    // Authorize + code exchange while cooldown is elapsed still never sees a background refresh.
    const auth = try runtime.authorizeOauth(.{
        .attempt_id = 1,
        .server_id = oauth_id,
        .resource = "https://mcp.example.test/mcp",
        .issuer = "https://issuer.example.test",
        .scopes = &.{"read"},
        .redirect_uri = "http://127.0.0.1:43123/auth/callback",
    });
    try std.testing.expect(auth == .ready);
    try std.testing.expect(runtime.advanceAuthorization("oauth-login-1", .awaiting_browser));
    try std.testing.expect(!runtime.retryExhaustedConnections());
    const exchange = try runtime.beginOauthCodeExchange(oauth_id);
    try std.testing.expect(exchange == .started);
    try std.testing.expect(runtime.advanceAuthorization("oauth-login-1", .exchanging));
    var access = "tok-a".*;
    var refresh = "tok-r".*;
    try std.testing.expectEqual(.saved, try runtime.completeOauthCodeExchange(.{
        .operation_id = exchange.started.operation.id,
        .server_id = oauth_id,
        .access_token = &access,
        .refresh_token = &refresh,
        .expires_at_unix_ms = 90_000,
    }));
    try std.testing.expect(runtime.finishAuthorization("oauth-login-1", null));
}

test "driveConnectionRecovery skips during active OAuth authorization and resumes once authorization finishes" {
    {
        var effects: OauthTestEffects = .{};
        var harness: TestHarness = .{ .now_ms = 10_000 };
        var setup = try twoServerOauthRuntime(&effects, &harness, "client_registration_required");
        var runtime = &setup.runtime;
        defer shutdownTestRuntime(runtime);
        const broken_id = setup.broken_id;
        const oauth_id = setup.oauth_id;
        const broken_source = try testServerSource(runtime, 0);

        try std.testing.expect(try runtime.observeConnectionLoss(broken_id, broken_source));
        try std.testing.expect(harness.queued != null);
        {
            const health = [_]ActivationServer{ testHealth(broken_id, .unavailable), testHealth("mcp-other", .ready) };
            const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
            try finishQueuedTestRefresh(runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
        }
        try std.testing.expectEqual(@as(usize, 1), runtime.state.connection_losses.items.len);
        try std.testing.expectEqual(@as(u8, 1), runtime.state.connection_losses.items[0].attempts);
        try std.testing.expect(!runtime.state.connection_losses.items[0].exhausted);
        const second_due = runtime.state.connection_losses.items[0].next_attempt_ms orelse return error.TestUnexpectedResult;
        const starts_before = runtime.refresh_log.counts.starts.get(.connection_lost);

        var start = (try runtime.beginAuthorization(1, oauth_id, "oauth-drive-recovery-1")) orelse return error.TestUnexpectedResult;
        defer start.deinit();
        try std.testing.expect(runtime.advanceAuthorization("oauth-drive-recovery-1", .awaiting_consent));

        harness.now_ms = second_due;
        try std.testing.expect(!runtime.driveConnectionRecovery());
        try std.testing.expect(runtime.onRefreshTimer());
        try std.testing.expect(harness.queued == null);
        try std.testing.expectEqual(@as(?u64, null), runtime.state.connection_losses.items[0].recovery_generation);
        try std.testing.expectEqual(@as(u8, 1), runtime.state.connection_losses.items[0].attempts);
        try std.testing.expectEqual(starts_before, runtime.refresh_log.counts.starts.get(.connection_lost));

        const reg = try runtime.beginOauthDynamicRegistration(.{
            .server_id = oauth_id,
            .resource = "https://mcp.example.test/mcp",
            .issuer = "https://issuer.example.test",
            .scopes = &.{"read"},
            .redirect_uri = "http://127.0.0.1:43123/auth/callback",
        });
        try std.testing.expect(reg == .started);
        try std.testing.expect(runtime.advanceAuthorization("oauth-drive-recovery-1", .registering));
        try std.testing.expect(!runtime.driveConnectionRecovery());
        try std.testing.expect(harness.queued == null);
        try std.testing.expectEqual(starts_before, runtime.refresh_log.counts.starts.get(.connection_lost));

        try std.testing.expectEqual(.saved, try runtime.completeOauthDynamicRegistration(.{
            .operation_id = reg.started.id,
            .server_id = oauth_id,
            .client_id = "client-1",
            .token_endpoint_auth_method = "none",
            .client_secret = null,
        }));
        try std.testing.expect(!runtime.driveConnectionRecovery());
        try std.testing.expect(harness.queued == null);
        try std.testing.expectEqual(starts_before, runtime.refresh_log.counts.starts.get(.connection_lost));

        try std.testing.expect(runtime.finishAuthorization("oauth-drive-recovery-1", null));
        try std.testing.expect(runtime.driveConnectionRecovery());
        try std.testing.expect(harness.queued != null);
        try std.testing.expect(runtime.state.connection_losses.items[0].recovery_generation != null);
        try std.testing.expectEqual(starts_before + 1, runtime.refresh_log.counts.starts.get(.connection_lost));
    }

    {
        var effects: OauthTestEffects = .{};
        var harness: TestHarness = .{ .now_ms = 10_000 };
        var setup = try twoServerOauthRuntime(&effects, &harness, "client_registration_required");
        var runtime = &setup.runtime;
        defer shutdownTestRuntime(runtime);
        const broken_id = setup.broken_id;
        const oauth_id = setup.oauth_id;
        const broken_source = try testServerSource(runtime, 0);

        var start = (try runtime.beginAuthorization(1, oauth_id, "oauth-drive-recovery-2")) orelse return error.TestUnexpectedResult;
        defer start.deinit();
        try std.testing.expect(runtime.advanceAuthorization("oauth-drive-recovery-2", .awaiting_consent));
        const reg = try runtime.beginOauthDynamicRegistration(.{
            .server_id = oauth_id,
            .resource = "https://mcp.example.test/mcp",
            .issuer = "https://issuer.example.test",
            .scopes = &.{"read"},
            .redirect_uri = "http://127.0.0.1:43123/auth/callback",
        });
        try std.testing.expect(reg == .started);
        try std.testing.expect(runtime.finishAuthorization("oauth-drive-recovery-2", null));
        try std.testing.expect(runtime.state.authorization_operation == null);

        const starts_before = runtime.refresh_log.counts.starts.get(.connection_lost);
        try std.testing.expect(try runtime.observeConnectionLoss(broken_id, broken_source));
        try std.testing.expect(!runtime.driveConnectionRecovery());
        try std.testing.expect(harness.queued == null);
        try std.testing.expectEqual(@as(usize, 1), runtime.state.connection_losses.items.len);
        try std.testing.expectEqual(@as(?u64, null), runtime.state.connection_losses.items[0].recovery_generation);
        try std.testing.expectEqual(@as(u8, 0), runtime.state.connection_losses.items[0].attempts);
        try std.testing.expectEqual(starts_before, runtime.refresh_log.counts.starts.get(.connection_lost));
    }
}

test "fifth catalog failure carrying a connection loss attempt increments attempts, exhausts, and records cooldown" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer shutdownTestRuntime(&t.runtime);
    try t.firstCatalog();

    // Reach 4 failed reconnection attempts via healthy-peer refreshes so catalog
    // refresh_failures is still 0, then add 4 catalog failures to align the
    // 5th catalog failure with the 5th reconnection attempt.
    try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
    for (0..4) |_| {
        if (t.harness.queued == null) {
            t.harness.now_ms = t.loss().next_attempt_ms orelse return error.TestUnexpectedResult;
            try std.testing.expect(t.runtime.onRefreshTimer());
        }
        try t.refresh(.unavailable);
    }
    try std.testing.expectEqual(@as(u8, 4), t.loss().attempts);
    try std.testing.expect(!t.loss().exhausted);
    const fifth_due = t.loss().next_attempt_ms orelse return error.TestUnexpectedResult;

    // Drive 4 catalog-level failures before the 5th connection-loss attempt is due.
    t.runtime.state.refresh_failures = 4;
    t.harness.now_ms = fifth_due;
    try std.testing.expect(t.runtime.onRefreshTimer());
    try std.testing.expect(t.harness.queued != null);
    try std.testing.expect(t.loss().recovery_generation != null);

    // Complete this refresh as catalog-level .unavailable (5th consecutive catalog failure
    // AND 5th connection-loss attempt).
    t.harness.now_ms += 1_500;
    const ended_ms = t.harness.now_ms;
    try finishQueuedTestRefresh(&t.runtime, &t.harness, .{ .unavailable = .refresh_failed });

    try std.testing.expect(t.runtime.state.refresh_paused);
    try std.testing.expectEqual(@as(?state_module.RefreshPauseReason, .consecutive_failures), t.runtime.state.refresh_pause_reason);
    try std.testing.expectEqual(@as(u8, 5), t.runtime.state.refresh_failures);
    // recovery_generation was NOT cleared prematurely before settleConnectionLosses.
    try std.testing.expectEqual(@as(u8, 5), t.loss().attempts);
    try std.testing.expect(t.loss().exhausted);
    try std.testing.expectEqual(@as(?u64, ended_ms), t.loss().last_attempt_ended_ms);
    try std.testing.expectEqual(@as(?u64, null), t.loss().recovery_generation);
    try std.testing.expectEqual(@as(?u64, null), t.loss().next_attempt_ms);
}

test "real all-servers-down consecutive_failures pause retries once per cooldown, stays paused on failure, recovers, and never bypasses apply_outcome_unknown" {
    // Part 1: real all-servers-down path with NO manual clearing of refresh_failures / refresh_paused.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));

        for (0..5) |idx| {
            if (idx > 0) {
                t.harness.now_ms = t.runtime.state.refresh_deadline_ms orelse return error.TestUnexpectedResult;
                try std.testing.expect(t.runtime.onRefreshTimer());
            }
            try std.testing.expect(t.harness.queued != null);
            t.harness.now_ms += 1_000;
            try finishQueuedTestRefresh(&t.runtime, &t.harness, .{ .unavailable = .refresh_failed });
        }
        const pause_ms = t.harness.now_ms;
        try std.testing.expect(t.runtime.state.refresh_paused);
        try std.testing.expectEqual(@as(?state_module.RefreshPauseReason, .consecutive_failures), t.runtime.state.refresh_pause_reason);
        // Timer alone must not poll while paused.
        t.harness.now_ms = pause_ms + 59_999;
        _ = t.runtime.onRefreshTimer();
        try std.testing.expect(t.harness.queued == null);
        // Before 1m cooldown: retryExhaustedConnections does not trigger.
        try std.testing.expect(!t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued == null);

        // At 1m cooldown: allows 1 refresh while paused.
        t.harness.now_ms = pause_ms + 60_000;
        try std.testing.expect(t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued != null);
        try t.expectStatus("disconnected", "reconnecting");
        // Failing again keeps refresh_paused = true and steps cooldown to 5m.
        t.harness.now_ms += 1_000;
        const fail1_ms = t.harness.now_ms;
        try finishQueuedTestRefresh(&t.runtime, &t.harness, .{ .unavailable = .refresh_failed });
        try std.testing.expect(t.runtime.state.refresh_paused);
        try std.testing.expectEqual(@as(?state_module.RefreshPauseReason, .consecutive_failures), t.runtime.state.refresh_pause_reason);
        try t.expectStatus("disconnected", "stopped");

        // Silent at 60s and 299.999s; triggers at 300s and recovers when server is back.
        t.harness.now_ms = fail1_ms + 299_999;
        try std.testing.expect(!t.runtime.retryExhaustedConnections());
        t.harness.now_ms = fail1_ms + 300_000;
        try std.testing.expect(t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued != null);
        t.harness.now_ms += 1_000;
        try t.refresh(.ready);
        try std.testing.expect(!t.runtime.state.refresh_paused);
        try std.testing.expectEqual(@as(?state_module.RefreshPauseReason, null), t.runtime.state.refresh_pause_reason);
        try std.testing.expectEqual(@as(u8, 0), t.runtime.state.refresh_failures);
        try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
        try t.expectStatus("ready", null);
    }

    // Part 2: apply_outcome_unknown pause is NEVER touched regardless of elapsed time.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        try std.testing.expect(try t.runtime.beginConfigurationApply(1));
        try std.testing.expect(t.runtime.failConfigurationApply(1, .unknown));
        try std.testing.expect(t.runtime.state.refresh_paused);
        try std.testing.expectEqual(@as(?state_module.RefreshPauseReason, .apply_outcome_unknown), t.runtime.state.refresh_pause_reason);
        t.harness.now_ms += 2 * std.time.ms_per_hour;
        try std.testing.expect(!t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued == null);
    }
}

test "queued auto-retry cancels on user mutation or authorization; running auto-retry projects refreshing and promotes manual refresh without busy" {
    // Branch 1: .queued background auto-retry cancelled synchronously on user management action.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        try exhaustConnectionLossForTest(&t);
        const exhausted_ended = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
        const attempts_before = t.loss().attempts;
        const failures_before = t.loss().cooldown_failures;

        t.harness.now_ms = exhausted_ended + ConnectionLoss.cooldownDelayMs(0);
        try std.testing.expect(t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued != null);
        const queued_job = t.runtime.refresh_job orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(refresh_job.State.queued, queued_job.state.load(.acquire));

        // User edits/renames/disables while the auto-retry is still .queued: cancels it and succeeds.
        const generation = try testDesiredGeneration(&t.runtime);
        try std.testing.expectEqual(configuration.ManagementOutcome.saved, try t.runtime.renameServer(generation, .{
            .server_id = test_server_id,
            .display_name = "Renamed While Queued",
        }));
        try std.testing.expect(t.harness.queued == null);
        try std.testing.expect(t.runtime.refresh_job == null);
        // Cancelled queued auto-retry did NOT count as failure or advance cooldown.
        try std.testing.expectEqual(attempts_before, t.loss().attempts);
        try std.testing.expectEqual(failures_before, t.loss().cooldown_failures);
        try std.testing.expectEqual(@as(?u64, exhausted_ended), t.loss().last_attempt_ended_ms);
        try std.testing.expectEqual(@as(?u64, null), t.loss().recovery_generation);
        try std.testing.expectEqual(@as(u8, 0), t.runtime.state.refresh_failures);
    }

    // Branch 1b: .queued background auto-retry cancelled synchronously on OAuth beginAuthorization.
    {
        var effects: OauthTestEffects = .{};
        var harness: TestHarness = .{ .now_ms = 10_000 };
        var setup = try twoServerOauthRuntime(&effects, &harness, "consent_required");
        var runtime = &setup.runtime;
        defer shutdownTestRuntime(runtime);
        const broken_id = setup.broken_id;
        const oauth_id = setup.oauth_id;
        const broken_source = try testServerSource(runtime, 0);
        try std.testing.expect(try runtime.observeConnectionLoss(broken_id, broken_source));
        for (0..5) |_| {
            if (harness.queued == null) {
                harness.now_ms = runtime.state.connection_losses.items[0].next_attempt_ms orelse return error.TestUnexpectedResult;
                try std.testing.expect(runtime.onRefreshTimer());
            }
            const health = [_]ActivationServer{ testHealth(broken_id, .unavailable), testHealth("mcp-other", .ready) };
            const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
            try finishQueuedTestRefresh(runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
        }
        harness.now_ms += ConnectionLoss.cooldownDelayMs(0);
        try std.testing.expect(runtime.retryExhaustedConnections());
        try std.testing.expect(harness.queued != null);
        try std.testing.expect(runtime.canBeginAuthorization(1, oauth_id));
        var start = (try runtime.beginAuthorization(1, oauth_id, "auth-cancels-queued")) orelse return error.TestUnexpectedResult;
        defer start.deinit();
        try std.testing.expect(harness.queued == null);
        try std.testing.expect(runtime.refresh_job == null);
    }

    // Branches 2 & 3: .running auto-retry honestly projects refreshing/reconnecting with mutations rejected,
    // and manual requestRefresh promotes it in place without returning busy (false).
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        try exhaustConnectionLossForTest(&t);
        const exhausted_ended = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
        t.harness.now_ms = exhausted_ended + ConnectionLoss.cooldownDelayMs(0);
        try std.testing.expect(t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued != null);

        // Simulate worker claiming the job (.queued -> .running).
        t.harness.queued = null;
        const running_job = t.runtime.refresh_job orelse return error.TestUnexpectedResult;
        running_job.state.store(.running, .release);

        var bytes: [16 * 1024]u8 = undefined;
        var parsed = try t.parsedProjection(&bytes);
        defer parsed.deinit();
        const op_val = parsed.value.object.get("operation") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("refreshing", op_val.string);
        const servers_val = parsed.value.object.get("servers") orelse return error.TestUnexpectedResult;
        const server_obj = servers_val.array.items[0].object;
        const can_auth = server_obj.get("canAuthorize") orelse return error.TestUnexpectedResult;
        const recovery = server_obj.get("connectionRecovery") orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(false, can_auth.bool);
        try std.testing.expectEqualStrings("reconnecting", recovery.string);

        // Mutation while .running is honestly rejected (cannot cancel a running job).
        const generation = try testDesiredGeneration(&t.runtime);
        try std.testing.expectEqual(configuration.ManagementOutcome.rejected, try t.runtime.setServerEnabled(generation, .{
            .server_id = test_server_id,
            .enabled = false,
        }));

        // Branch 3: user clicks manual refresh while auto-retry is .running -> promotes in place,
        // resets reconnection & cooldown budgets, returns true (not busy), and does not enqueue a 2nd job.
        const starts_before = t.runtime.refresh_log.counts.starts.get(.connection_lost);
        try std.testing.expect(try t.runtime.requestRefresh(false));
        try std.testing.expectEqual(starts_before, t.runtime.refresh_log.counts.starts.get(.connection_lost));
        try std.testing.expect(!t.loss().exhausted);
        try std.testing.expectEqual(@as(u8, 0), t.loss().attempts);
        try std.testing.expectEqual(@as(u8, 0), t.loss().cooldown_failures);
        // A second manual refresh while the promoted refresh is still running returns false (busy).
        try std.testing.expect(!try t.runtime.requestRefresh(false));

        // Finish the running job cleanly.
        const health = [_]ActivationServer{ testHealth(test_server_id, .ready), testHealth("mcp-other", .ready) };
        const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
        running_job.outcome = .{ .activated = .{
            .activation = try testActivation(&t.harness, &health, &catalog),
            .selection = null,
        } };
        running_job.state.store(.completed, .release);
        try std.testing.expect(t.runtime.syncRefreshJob());
        try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    }
}

test "beginShutdown and finishShutdownAfterExecutorJoin cleanly reclaim queued and running auto-retry jobs" {
    // Case 1: shutdown while auto-retry job is .queued.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        try t.firstCatalog();
        try exhaustConnectionLossForTest(&t);
        const ended = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
        t.harness.now_ms = ended + ConnectionLoss.cooldownDelayMs(0);
        try std.testing.expect(t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.runtime.refresh_job != null);

        t.runtime.beginShutdown();
        t.runtime.finishShutdownAfterExecutorJoin();
        try std.testing.expect(t.runtime.refresh_job == null);
        t.deinit();
    }

    // Case 2: shutdown while auto-retry job is .running (worker finishes before join completes).
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        try t.firstCatalog();
        try exhaustConnectionLossForTest(&t);
        const ended = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
        t.harness.now_ms = ended + ConnectionLoss.cooldownDelayMs(0);
        try std.testing.expect(t.runtime.retryExhaustedConnections());
        t.harness.queued = null;
        const job = t.runtime.refresh_job orelse return error.TestUnexpectedResult;
        job.state.store(.running, .release);

        t.runtime.beginShutdown();
        try std.testing.expect(t.runtime.refresh_job != null);
        // Simulate executor worker completing before join returns.
        job.outcome = .{ .unavailable = .{ .activation = .refresh_failed } };
        job.state.store(.completed, .release);
        t.runtime.finishShutdownAfterExecutorJoin();
        try std.testing.expect(t.runtime.refresh_job == null);
        t.deinit();
    }
}

test "staggered exhausted servers update cooldown together after one full refresh" {
    const id_a = "mcp-aaaaaaaaaaaaaaaaaaaa";
    const id_b = "mcp-bbbbbbbbbbbbbbbbbbbb";
    var server_a: configuration.ServerWire = .{
        .id = id_a,
        .namespace = "alpha",
        .display_name = "Alpha",
        .enabled = true,
        .negotiation = "automatic",
        .timeout_ms = 1_000,
        .transport = .{ .kind = "streamable_http", .url = "https://alpha.example.test/mcp" },
        .auth = .{ .kind = "none", .oauth = null },
        .connection_approval = null,
        .tools = &.{},
    };
    const fp_a = configuration.connectionFingerprint(server_a);
    server_a.connection_approval = .{ .fingerprint = &fp_a };
    var server_b: configuration.ServerWire = .{
        .id = id_b,
        .namespace = "beta",
        .display_name = "Beta",
        .enabled = true,
        .negotiation = "automatic",
        .timeout_ms = 1_000,
        .transport = .{ .kind = "streamable_http", .url = "https://beta.example.test/mcp" },
        .auth = .{ .kind = "none", .oauth = null },
        .connection_approval = null,
        .tools = &.{},
    };
    const fp_b = configuration.connectionFingerprint(server_b);
    server_b.connection_approval = .{ .fingerprint = &fp_b };
    var servers = [_]configuration.ServerWire{ server_a, server_b };
    const registry: configuration.RegistryWire = .{
        .schema_version = configuration.schema_version,
        .generation = 1,
        .oauth_operation = null,
        .servers = &servers,
    };
    var encoded_buf: [8192]u8 = undefined;
    const encoded = try configuration.encode(&encoded_buf, registry, test_limits);
    var effects: OauthTestEffects = .{};
    var harness: TestHarness = .{ .now_ms = 10_000 };
    var runtime = try effects.restoredRuntime(&harness, encoded);
    defer shutdownTestRuntime(&runtime);

    const src_a = try testServerSource(&runtime, 0);
    const src_b = try testServerSource(&runtime, 1);
    // Put A and B in staggered exhausted states: A ended at 100_000, B ended at 130_000.
    try std.testing.expect(try runtime.observeConnectionLoss(id_a, src_a));
    {
        const health = [_]ActivationServer{ testHealth(id_a, .unavailable), testHealth(id_b, .ready), testHealth("mcp-other", .ready) };
        const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
        try finishQueuedTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
    }
    harness.now_ms += 2_000;
    try std.testing.expect(try runtime.observeConnectionLoss(id_b, src_b));
    {
        const health = [_]ActivationServer{ testHealth(id_a, .unavailable), testHealth(id_b, .unavailable), testHealth("mcp-other", .ready) };
        const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
        try finishQueuedTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
    }
    runtime.state.connection_losses.items[0].attempts = ConnectionLoss.max_attempts;
    runtime.state.connection_losses.items[0].exhausted = true;
    runtime.state.connection_losses.items[0].next_attempt_ms = null;
    runtime.state.connection_losses.items[0].recovery_generation = null;
    runtime.state.connection_losses.items[0].last_attempt_ended_ms = 100_000;
    runtime.state.connection_losses.items[1].attempts = ConnectionLoss.max_attempts;
    runtime.state.connection_losses.items[1].exhausted = true;
    runtime.state.connection_losses.items[1].next_attempt_ms = null;
    runtime.state.connection_losses.items[1].recovery_generation = null;
    runtime.state.connection_losses.items[1].last_attempt_ended_ms = 130_000;

    // At 160_000: A is due (60s), B is not (30s). One full refresh runs for both.
    harness.now_ms = 160_000;
    try std.testing.expect(runtime.retryExhaustedConnections());
    try std.testing.expect(harness.queued != null);
    try std.testing.expect(runtime.state.connection_losses.items[0].recovery_generation != null);
    try std.testing.expect(runtime.state.connection_losses.items[1].recovery_generation != null);

    // Refresh completes at 165_000 with both still unavailable.
    harness.now_ms = 165_000;
    {
        const health = [_]ActivationServer{ testHealth(id_a, .unavailable), testHealth(id_b, .unavailable), testHealth("mcp-other", .ready) };
        const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
        try finishQueuedTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
    }
    // BOTH A and B have last_attempt_ended_ms == 165_000 and cooldown_failures == 1 (5m).
    try std.testing.expectEqual(@as(?u64, 165_000), runtime.state.connection_losses.items[0].last_attempt_ended_ms);
    try std.testing.expectEqual(@as(?u64, 165_000), runtime.state.connection_losses.items[1].last_attempt_ended_ms);
    try std.testing.expectEqual(@as(u8, 1), runtime.state.connection_losses.items[0].cooldown_failures);
    try std.testing.expectEqual(@as(u8, 1), runtime.state.connection_losses.items[1].cooldown_failures);

    // B's old 190_000 deadline and 165_000 + 60s and 165_000 + 299.999s trigger NOTHING.
    for ([_]u64{ 190_000, 225_000, 165_000 + 299_999 }) |ts| {
        harness.now_ms = ts;
        try std.testing.expect(!runtime.retryExhaustedConnections());
        try std.testing.expect(harness.queued == null);
    }
    // At 165_000 + 300_000 (5m): one single refresh runs.
    harness.now_ms = 165_000 + 300_000;
    try std.testing.expect(runtime.retryExhaustedConnections());
    try std.testing.expect(harness.queued != null);
    const health = [_]ActivationServer{ testHealth(id_a, .ready), testHealth(id_b, .ready), testHealth("mcp-other", .ready) };
    const catalog = [_]agent.McpCatalogServer{testCatalogServer(std.time.ms_per_hour)};
    try finishQueuedTestRefresh(&runtime, &harness, .{ .activated = try testActivation(&harness, &health, &catalog) });
    try std.testing.expectEqual(@as(usize, 0), runtime.state.connection_losses.items.len);
}

test "cooldown ladder steps 1m -> 5m -> 15m -> 15m and resets to 1m on recovery or manual refresh" {
    var t: ConnectionLossTest = .{};
    try t.init("streamable_http");
    defer shutdownTestRuntime(&t.runtime);
    try t.firstCatalog();
    try exhaustConnectionLossForTest(&t);

    // Step 1: 60s -> fails -> steps to 300s (5m).
    const t0 = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
    t.harness.now_ms = t0 + 59_999;
    try std.testing.expect(!t.runtime.retryExhaustedConnections());
    t.harness.now_ms = t0 + 60_000;
    try std.testing.expect(t.runtime.retryExhaustedConnections());
    t.harness.now_ms += 1_000;
    const t1 = t.harness.now_ms;
    try t.refresh(.unavailable);
    try std.testing.expectEqual(@as(u8, 1), t.loss().cooldown_failures);

    // Step 2: 300s -> fails -> steps to 900s (15m).
    t.harness.now_ms = t1 + 299_999;
    try std.testing.expect(!t.runtime.retryExhaustedConnections());
    t.harness.now_ms = t1 + 300_000;
    try std.testing.expect(t.runtime.retryExhaustedConnections());
    t.harness.now_ms += 1_000;
    const t2 = t.harness.now_ms;
    try t.refresh(.unavailable);
    try std.testing.expectEqual(@as(u8, 2), t.loss().cooldown_failures);

    // Step 3: 900s -> fails -> stays capped at 900s (15m).
    t.harness.now_ms = t2 + 899_999;
    try std.testing.expect(!t.runtime.retryExhaustedConnections());
    t.harness.now_ms = t2 + 900_000;
    try std.testing.expect(t.runtime.retryExhaustedConnections());
    t.harness.now_ms += 1_000;
    const t3 = t.harness.now_ms;
    try t.refresh(.unavailable);
    try std.testing.expectEqual(@as(u8, 2), t.loss().cooldown_failures);

    // Step 4: still 900s -> manual refresh resets cooldown back to 60s!
    t.harness.now_ms = t3 + 899_999;
    try std.testing.expect(!t.runtime.retryExhaustedConnections());
    try std.testing.expect(try t.runtime.requestRefresh(false));
    try std.testing.expectEqual(@as(u8, 0), t.loss().cooldown_failures);
    try std.testing.expect(!t.loss().exhausted);
    // Re-exhaust after manual refresh -> initial cooldown is 60s again!
    var attempts: usize = 0;
    while (!t.loss().exhausted) : (attempts += 1) {
        if (attempts >= ConnectionLoss.max_attempts) return error.TestUnexpectedResult;
        if (t.harness.queued == null) {
            t.harness.now_ms = t.loss().next_attempt_ms orelse return error.TestUnexpectedResult;
            try std.testing.expect(t.runtime.onRefreshTimer());
        }
        t.harness.now_ms += 1_000;
        try t.refresh(.unavailable);
    }
    try std.testing.expectEqual(@as(u8, 0), t.loss().cooldown_failures);
    const t4 = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
    t.harness.now_ms = t4 + 60_000;
    try std.testing.expect(t.runtime.retryExhaustedConnections());
    // Recovery succeeds -> clears loss; a subsequent future exhaustion also starts at 60s.
    t.harness.now_ms += 1_000;
    try t.refresh(.ready);
    try std.testing.expectEqual(@as(usize, 0), t.runtime.state.connection_losses.items.len);
    t.harness.now_ms += 2_000;
    try exhaustConnectionLossForTest(&t);
    try std.testing.expectEqual(@as(u8, 0), t.loss().cooldown_failures);
    const t5 = t.loss().last_attempt_ended_ms orelse return error.TestUnexpectedResult;
    t.harness.now_ms = t5 + 60_000;
    try std.testing.expect(t.runtime.retryExhaustedConnections());
    try t.refresh(.ready);
}

test "exhausted MCP cooldown retry skips healthy, non-exhausted, disabled, and removed servers" {
    // Healthy server: nothing to retry.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        t.harness.now_ms += 10 * std.time.ms_per_min;
        try std.testing.expect(!t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued == null);
    }
    // Non-exhausted loss: waits on its normal backoff timer, not cooldown retry.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        try std.testing.expect(try t.runtime.observeConnectionLoss(test_server_id, t.source));
        try t.refresh(.unavailable);
        try std.testing.expect(!t.loss().exhausted);
        t.harness.now_ms += 10 * std.time.ms_per_min;
        try std.testing.expect(!t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued == null);
    }
    // Disabled server: pruned and never retried.
    {
        var t: ConnectionLossTest = .{};
        try t.init("streamable_http");
        defer shutdownTestRuntime(&t.runtime);
        try t.firstCatalog();
        try exhaustConnectionLossForTest(&t);
        const generation = try testDesiredGeneration(&t.runtime);
        try std.testing.expectEqual(configuration.ManagementOutcome.saved, try t.runtime.setServerEnabled(generation, .{
            .server_id = test_server_id,
            .enabled = false,
        }));
        t.harness.now_ms += 10 * std.time.ms_per_min;
        try std.testing.expect(!t.runtime.retryExhaustedConnections());
        try std.testing.expect(t.harness.queued == null);
    }
}
