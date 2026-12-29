//! Product Control-held Product MCP runtime state and freshness authority.
//! This module owns product state, not Product Control executor workers.

const std = @import("std");
const lifecycle = @import("metawork_agent_contract");
const mcp_configuration = @import("product_mcp_configuration");

pub const McpHostCapabilities = struct {
    connection_approval: bool = false,
    secret_capture: bool = false,
    oauth: bool = false,
};

/// Successful Product Control initialization consumes `preparation` and
/// `activation`; failure consumes neither. App clears its optional activation
/// owner only after init returns successfully.
pub const McpStartupConfiguration = struct {
    preparation: ?*mcp_configuration.Preparation = null,
    activation: ?*lifecycle.McpActivation = null,
    activation_failed: bool = false,
    management: ?mcp_configuration.ManagementConfiguration = null,
    host_capabilities: McpHostCapabilities = .{},
};

pub const McpAdmissionBlockReason = enum {
    pending_restart,
    alignment_unknown,
    refreshing,
    activation_unavailable,
    persistence_outcome_unknown,
    management_recovery_required,
    shutting_down,
};

pub const McpAdmissionReady = struct {
    selection: ?*lifecycle.McpSelection,
    catalog_generation: ?u64,
};

pub const McpAdmissionAuthority = union(enum) {
    ready: McpAdmissionReady,
    blocked: McpAdmissionBlockReason,

    pub fn deinit(self: *McpAdmissionAuthority) void {
        switch (self.*) {
            .ready => |ready| if (ready.selection) |selection| selection.deinit(),
            .blocked => {},
        }
        self.* = undefined;
    }
};

pub const RecoveryMcpAuthority = struct {
    selection: ?*lifecycle.McpSelection,
    catalog_generation: ?u64,

    pub fn deinit(self: *RecoveryMcpAuthority) void {
        if (self.selection) |selection| selection.deinit();
        self.* = undefined;
    }
};

pub const McpOauthRefreshBinding = struct {
    pub const RuntimeBinding = enum { absent, matching_descriptor, retained_descriptor };

    arena: std.heap.ArenaAllocator,
    operation_id: []const u8,
    server_id: []const u8,
    endpoint: []const u8,
    private_endpoint: ?mcp_configuration.SensitiveEndpointWire = null,
    resource: []const u8,
    private_resource: ?mcp_configuration.SensitiveEndpointWire = null,
    issuer: []const u8,
    scopes: []const []const u8,
    client_id: []const u8,
    token_endpoint_auth_method: []const u8,
    client_secret_ref: ?[]const u8,
    refresh_token_ref: []const u8,
    consent_epoch: u64,
    token_revision: u64,

    /// Product proof at operation begin; apply shares the durable marker boundary.
    runtime_binding: RuntimeBinding,

    pub fn deinit(self: *McpOauthRefreshBinding) void {
        if (self.private_endpoint != null) std.crypto.secureZero(u8, @constCast(self.endpoint));
        if (self.private_resource != null) std.crypto.secureZero(u8, @constCast(self.resource));
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const McpOauthRefreshBeginOutcome = union(enum) {
    started: McpOauthRefreshBinding,
    rejected,
    persistence_outcome_unknown,
};

pub const McpOauthAuthorizationPlan = struct {
    attempt_id: u64,
    server_id: []const u8,
    issuer: []const u8,
    resource: []const u8,
    private_resource_identity: ?[]const u8 = null,
    scopes: []const []const u8,
    redirect_uri: []const u8,
};

pub const McpOauthAuthorizationBinding = struct {
    attempt_id: u64,
    server_id: []const u8,
    issuer: []const u8,
    resource: []const u8,
    private_resource: ?mcp_configuration.SensitiveEndpointWire = null,
    scopes: []const []const u8,
    redirect_uri: []const u8,
    client_id: []const u8,
};

pub const McpOauthAuthorizationOutcome = union(enum) {
    ready: McpOauthAuthorizationBinding,
    rejected,
    persistence_outcome_unknown,
};

pub const McpOauthOperationHandle = struct {
    id: []const u8,
    server_id: []const u8,
};

pub const McpOauthCodeExchangeBinding = struct {
    operation: McpOauthOperationHandle,
    issuer: []const u8,
    client_id: []const u8,
    token_endpoint_auth_method: []const u8,
    client_secret_ref: ?[]const u8,
    resource: []const u8,
    private_resource: ?mcp_configuration.SensitiveEndpointWire = null,
    redirect_uri: []const u8,
};

pub const McpOauthOperationBeginOutcome = union(enum) {
    started: McpOauthOperationHandle,
    rejected,
    persistence_outcome_unknown,
};

pub const McpOauthCodeExchangeBeginOutcome = union(enum) {
    started: McpOauthCodeExchangeBinding,
    rejected,
    persistence_outcome_unknown,
};

pub const McpOauthExpiry = struct {
    server_id: []const u8,
    expires_at_unix_ms: u64,
    refresh: bool = true,
    runtime_loaded: bool = true,
    consent_epoch: u64 = 0,
    token_revision: u64 = 0,
    source_fingerprint: [32]u8 = @splat(0),
};

pub const McpRuntimeAuthorizationFailure = struct {
    server_id: []const u8,
    source_fingerprint: [32]u8,
    reason: enum { challenge, http_rejection, expired_grant },
    consent_epoch: u64,
    token_revision: u64,
    challenge_scopes: []const []const u8,
    challenge_scopes_complete: bool,
};

pub const McpRuntimeAuthorizationFailureOutcome = enum {
    applied,
    stale,
    pending,
    rejected,
    persistence_outcome_unknown,
};

pub const McpAuthorizationPhase = enum {
    discovering,
    awaiting_consent,
    registering,
    awaiting_browser,
    exchanging,
    cancelling,
};

/// The OAuth step that ended an authorization operation without a grant.
pub const McpAuthorizationFailureStep = enum {
    discovery,
    registration,
    authorization,
    token_exchange,
};

pub const McpAuthorizationFailureReason = enum {
    network,
    timed_out,
    http_status,
    oauth_error,
    invalid_response,
    resource_mismatch,
    unsupported_server,
    browser_unavailable,
    invalid_callback,
    internal,
};

/// Terminal failure of one authorization operation, delivered with its
/// finish. Slices are borrowed for the call; Product keeps only an owned,
/// validated copy and never persists it. `error_code` and `description` are
/// remote OAuth text from which Application already removed any value that
/// echoes a secret the failed step sent.
pub const McpAuthorizationFailure = struct {
    pub const error_bytes: usize = 64;
    pub const description_bytes: usize = 256;

    step: McpAuthorizationFailureStep,
    reason: McpAuthorizationFailureReason,
    http_status: ?u16 = null,
    error_code: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

/// Process-local record of the latest failed authorization of one server.
/// The next failure replaces it; starting authorization of that server
/// again clears it.
pub const McpAuthorizationFailureRecord = struct {
    server_id: []u8,
    step: McpAuthorizationFailureStep,
    reason: McpAuthorizationFailureReason,
    http_status: ?u16,
    error_code: ?[]u8,
    description: ?[]u8,

    /// Fields outside the projected bounds are dropped, not cut.
    pub fn init(
        allocator: std.mem.Allocator,
        server_id: []const u8,
        failure: McpAuthorizationFailure,
    ) std.mem.Allocator.Error!McpAuthorizationFailureRecord {
        const owned_server_id = try allocator.dupe(u8, server_id);
        errdefer allocator.free(owned_server_id);
        const error_code = if (failure.error_code) |value|
            if (validFailureErrorCode(value)) try allocator.dupe(u8, value) else null
        else
            null;
        errdefer if (error_code) |value| allocator.free(value);
        const description = if (failure.description) |value|
            if (validFailureDescription(value)) try allocator.dupe(u8, value) else null
        else
            null;
        return .{
            .server_id = owned_server_id,
            .step = failure.step,
            .reason = failure.reason,
            .http_status = if (failure.http_status) |status|
                if (status >= 100 and status <= 599) status else null
            else
                null,
            .error_code = error_code,
            .description = description,
        };
    }

    pub fn deinit(self: *McpAuthorizationFailureRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.server_id);
        if (self.error_code) |value| allocator.free(value);
        if (self.description) |value| allocator.free(value);
        self.* = undefined;
    }
};

/// RFC 6749 section 5.2 `error` characters within the projected bound.
pub fn validFailureErrorCode(value: []const u8) bool {
    if (value.len == 0 or value.len > McpAuthorizationFailure.error_bytes) return false;
    for (value) |byte| if (byte < 0x20 or byte == '"' or byte == '\\' or byte > 0x7e) return false;
    return true;
}

/// Display text: bounded UTF-8 without control bytes.
pub fn validFailureDescription(value: []const u8) bool {
    if (value.len == 0 or value.len > McpAuthorizationFailure.description_bytes or
        !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

/// What a finished connection test established, in the Host's facts. Product
/// words none of it: the view derives a failure's reason code with the same
/// mapping a server row uses.
pub const McpConnectionTestResult = union(enum) {
    /// The test reached the server and listed its catalog: the tools it
    /// admitted and the catalog issues, each a tool it rejected.
    connected: struct { tool_count: u32, issue_count: u32 },
    /// The test ran and could not use the server.
    failed: McpConnectionTestFailure,
    /// The test itself could not run: its worker, its preparation, or the
    /// isolated Runtime it makes.
    unavailable,
};

/// The facts the Host observed about a server a test could not use. Each is
/// present only when it was observed: the last fact about a STDIO process the
/// test started, and the status of a failing HTTP response.
pub const McpConnectionTestFailure = struct {
    process: ?mcp_configuration.ProcessFact = null,
    http_status: ?u16 = null,
};

pub const McpConfigurationApplyState = enum {
    idle,
    applying,
    failed,
};

pub const McpConnectionTest = struct {
    server_id_storage: [64]u8 = undefined,
    server_id_len: usize = 0,
    /// Null while the test runs.
    result: ?McpConnectionTestResult = null,

    pub fn init(server_id: []const u8) ?McpConnectionTest {
        if (server_id.len == 0 or server_id.len > 64) return null;
        var result: McpConnectionTest = .{};
        @memcpy(result.server_id_storage[0..server_id.len], server_id);
        result.server_id_len = server_id.len;
        return result;
    }

    pub fn serverId(self: *const McpConnectionTest) []const u8 {
        return self.server_id_storage[0..self.server_id_len];
    }
};

pub const McpAuthorizationOperationView = struct {
    phase: McpAuthorizationPhase,
    server_id: []const u8,
    operation_id: []const u8,
};

pub const McpAuthorizationStart = struct {
    arena: std.heap.ArenaAllocator,
    operation_id: []const u8,
    server_id: []const u8,
    endpoint: []const u8,
    private_endpoint: ?mcp_configuration.SensitiveEndpointWire = null,
    registration_kind: []const u8,
    client_id: ?[]const u8,
    token_endpoint_auth_method: ?[]const u8,
    additional_scopes: []const []const u8,

    pub fn deinit(self: *McpAuthorizationStart) void {
        if (self.private_endpoint != null) std.crypto.secureZero(u8, @constCast(self.endpoint));
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const McpSecretCaptureTarget = union(enum) {
    stdio_environment: []const u8,
    http_header: []const u8,
    oauth_client_secret,
    installation_credential: []const u8,
};

pub const McpAuthorizationOperation = struct {
    phase: McpAuthorizationPhase,
    server_id: []u8,
    operation_id: []u8,

    pub fn deinit(self: *McpAuthorizationOperation, allocator: std.mem.Allocator) void {
        allocator.free(self.server_id);
        allocator.free(self.operation_id);
        self.* = undefined;
    }
};

pub fn ownMcpScopeUnion(
    allocator: std.mem.Allocator,
    first: []const []const u8,
    second: []const []const u8,
    max_scopes: usize,
) (std.mem.Allocator.Error || error{McpOauthScopeCapacity})![]const []const u8 {
    const scopes = try allocator.alloc([]const u8, max_scopes);
    var count: usize = 0;
    for (first) |scope| {
        if (count == max_scopes) return error.McpOauthScopeCapacity;
        scopes[count] = try allocator.dupe(u8, scope);
        count += 1;
    }
    for (second) |scope| {
        var duplicate = false;
        for (scopes[0..count]) |current| if (std.mem.eql(u8, current, scope)) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        if (count == max_scopes) return error.McpOauthScopeCapacity;
        scopes[count] = try allocator.dupe(u8, scope);
        count += 1;
    }
    std.mem.sort([]const u8, scopes[0..count], {}, struct {
        fn lessThan(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.lessThan);
    return scopes[0..count];
}

pub const McpPendingReauthorization = struct {
    arena: std.heap.ArenaAllocator,
    server_id: []const u8,
    consent_epoch: u64,
    scopes: []const []const u8,

    pub fn init(
        allocator: std.mem.Allocator,
        server_id: []const u8,
        consent_epoch: u64,
        existing: []const []const u8,
        incoming: []const []const u8,
        max_scopes: usize,
    ) (std.mem.Allocator.Error || error{McpOauthScopeCapacity})!McpPendingReauthorization {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const scopes = try ownMcpScopeUnion(
            owned,
            existing,
            incoming,
            max_scopes,
        );
        return .{
            .arena = arena,
            .server_id = try owned.dupe(u8, server_id),
            .consent_epoch = consent_epoch,
            .scopes = scopes,
        };
    }

    pub fn deinit(self: *McpPendingReauthorization) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// A prebuilt Application-owned HTTP snapshot replacement. `commit_fn` must
/// be allocation-free and is invoked exactly after the registry result is
/// known durable but before restored Admission is installed.
pub const McpOauthRuntimeCommit = struct {
    context: *anyopaque,
    commit_fn: *const fn (*anyopaque) void,

    pub fn commit(self: McpOauthRuntimeCommit) void {
        self.commit_fn(self.context);
    }
};

/// What one Task's Session holds: each selected tool with the source version
/// it was selected under. It owns no credential. Replaced when a Run's
/// admission replaces the Session's selection and released when the Task is
/// deleted. A member the user disabled, deleted or changed the source of is
/// kept only while that Task has a Run in progress: an idle Task's next Run
/// replaces its selection before any tool can be called. A member the user
/// still configures but cannot be reached for now stays held, idle or not:
/// the Session keeps its selection and grants, and AgentCore leaves out its
/// tools in each Run until the server is back.
pub const McpTaskReference = struct {
    pub const Tool = struct {
        server_id: []const u8,
        name: []const u8,
        fingerprint: [32]u8,
        /// Set when a Run starts while the user still configures this tool's
        /// member but it cannot be loaded: AgentCore leaves the tool out of
        /// that Run, so the Run keeps nothing loaded for it.
        unloadable_at_run_start: bool = false,
    };
    arena: std.heap.ArenaAllocator,
    task_id: u64,
    tools: []Tool,
    /// Whether the Task has a Run in progress.
    in_flight: bool = false,

    pub fn init(allocator: std.mem.Allocator, task_id: u64, selection: *const lifecycle.McpSelection, servers: []const mcp_configuration.ServerWire) (std.mem.Allocator.Error || error{InvalidMcpSelection})!McpTaskReference {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned = arena.allocator();
        const tools = try owned.alloc(Tool, selection.selectedTools().len);
        for (selection.selectedTools(), tools) |selected, *tool| {
            const applied = findMcpServer(servers, selected.server_id) orelse return error.InvalidMcpSelection;
            tool.* = .{ .server_id = try owned.dupe(u8, selected.server_id), .name = try owned.dupe(u8, selected.name), .fingerprint = mcp_configuration.runtimeDescriptorFingerprint(applied) };
        }
        return .{ .arena = arena, .task_id = task_id, .tools = tools };
    }

    pub fn deinit(self: *McpTaskReference) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

const membership_digest_domain = "metawork.mcp.membership.v1";

/// The membership digest of no MCP tool.
pub fn emptyMcpMembershipDigest() [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(membership_digest_domain, &digest, .{});
    return digest;
}

/// Digest of an MCP membership: every selected tool with the runtime
/// descriptor fingerprint of its server, independent of order. A null and an
/// empty selection share one digest, since both give a Session no MCP tool.
pub fn mcpMembershipDigest(
    allocator: std.mem.Allocator,
    selection: ?*const lifecycle.McpSelection,
    servers: []const mcp_configuration.ServerWire,
) (std.mem.Allocator.Error || error{InvalidMcpSelection})![32]u8 {
    const selected: []const lifecycle.McpActivationTool = if (selection) |value| value.selectedTools() else &.{};
    const tools = try allocator.alloc(McpTaskReference.Tool, selected.len);
    defer allocator.free(tools);
    for (selected, tools) |tool, *entry| {
        const applied = findMcpServer(servers, tool.server_id) orelse return error.InvalidMcpSelection;
        entry.* = .{ .server_id = tool.server_id, .name = tool.name, .fingerprint = mcp_configuration.runtimeDescriptorFingerprint(applied) };
    }
    return mcpMembershipDigestOf(tools);
}

/// The membership digest of `tools`, each with the source version it is
/// held under; sorts `tools` in place.
pub fn mcpMembershipDigestOf(tools: []McpTaskReference.Tool) [32]u8 {
    const order = struct {
        fn lessThan(_: void, left: McpTaskReference.Tool, right: McpTaskReference.Tool) bool {
            return switch (std.mem.order(u8, left.server_id, right.server_id)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, left.name, right.name),
            };
        }
    };
    std.mem.sort(McpTaskReference.Tool, tools, {}, order.lessThan);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(membership_digest_domain);
    for (tools) |tool| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, tool.server_id.len, .little);
        hash.update(&length);
        hash.update(tool.server_id);
        std.mem.writeInt(u64, &length, tool.name.len, .little);
        hash.update(&length);
        hash.update(tool.name);
        hash.update(&tool.fingerprint);
    }
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return digest;
}

/// Whether the user still configures `tool` as a Session took it: its
/// server is in `servers`, enabled, approved for its current connection,
/// under the same source version, and the tool is still checked. Whether
/// the server can be reached, its catalog is fresh or its OAuth grant is
/// usable right now does not count: those are availability, not membership.
pub fn mcpMembershipKeeps(servers: []const mcp_configuration.ServerWire, tool: McpTaskReference.Tool) bool {
    const server = findMcpServer(servers, tool.server_id) orelse return false;
    if (!mcp_configuration.serverEnabled(server) or server.connection_approval == null) return false;
    if (!std.mem.eql(u8, &mcp_configuration.runtimeDescriptorFingerprint(server), &tool.fingerprint)) return false;
    for (server.tools) |name| if (std.mem.eql(u8, name, tool.name)) return true;
    return false;
}

pub const RefreshCause = enum { user, ttl_expired, catalog_blocked, after_apply, retry, connection_lost };

pub const RefreshPauseReason = enum { consecutive_failures, apply_outcome_unknown };

/// AgentCore retired this member's connection after a FATAL exchange and only
/// a catalog refresh opens a replacement. Kept until a refresh that opened its
/// connections after the loss shows the server healthy, or the member leaves
/// the Runtime. Until then, further reports of a lost connection belong to it.
pub const ConnectionLoss = struct {
    server_id: []u8,
    source: [32]u8,
    /// The request generation of the first refresh that opens connections
    /// after the loss. Any refresh at least this new that shows the server
    /// healthy ends the loss, whatever started it and whatever the loss is
    /// doing: waiting, backing off or exhausted.
    reported_after: u64,
    /// The refresh standing in for this loss's next reconnection attempt,
    /// until it ends. Only its ending without the server healthy counts.
    recovery_generation: ?u64 = null,
    /// Reconnection refreshes that ended without the server healthy.
    attempts: u8 = 0,
    next_attempt_ms: ?u64 = null,
    /// Monotonic timestamp (ms) when the last reconnection attempt ended,
    /// used to enforce the cooldown ladder after exhaustion.
    last_attempt_ended_ms: ?u64 = null,
    /// Consecutive failed cooldown retries after exhaustion (0 -> 1m, 1 -> 5m, >=2 -> 15m).
    cooldown_failures: u8 = 0,
    /// Every attempt failed. Timer-driven reconnection stops; user activity
    /// (foreground return or task/message entry) may trigger a single cooldown
    /// retry, and any later refresh that finds the server healthy still ends it.
    exhausted: bool = false,

    /// Immediately, then these waits after each failed attempt.
    pub const retry_delays_ms = [_]u64{ 5_000, 30_000, 120_000, 300_000 };
    pub const max_attempts: u8 = retry_delays_ms.len + 1;
    /// Cooldown ladder after exhaustion or consecutive_failures catalog pause:
    /// 1m -> 5m -> 15m, remaining at 15m until recovery or explicit user refresh.
    pub const cooldown_delays_ms = [_]u64{
        1 * std.time.ms_per_min,
        5 * std.time.ms_per_min,
        15 * std.time.ms_per_min,
    };

    pub fn cooldownDelayMs(failures: u8) u64 {
        return cooldown_delays_ms[@min(@as(usize, failures), cooldown_delays_ms.len - 1)];
    }
};

/// The server is connected in `activation` and its catalog is still fresh:
/// what the MCP page shows as ready.
pub fn serverReady(activation: *const lifecycle.McpActivation, server_id: []const u8) bool {
    for (activation.serverHealth()) |health| {
        if (!std.mem.eql(u8, health.id, server_id)) continue;
        if (health.state != .ready) return false;
        const age = activation.catalogAgeMs() orelse return false;
        for (activation.catalogServers()) |server|
            if (std.mem.eql(u8, &server.binding_identity, &health.binding_identity))
                return server.fresh and age < server.ttl_remaining_ms;
        return false;
    }
    return false;
}

pub const McpProductState = struct {
    preparation: mcp_configuration.Preparation,
    activation: ?*lifecycle.McpActivation,
    activation_failed: bool,
    management: ?mcp_configuration.ManagementPort,
    admission: McpAdmissionAuthority,
    refresh_request_generation: u64 = 0,
    refresh_pending: ?RefreshCause = null,
    refresh_deadline_ms: ?u64 = null,
    expiry_deadline_ms: ?u64 = null,
    catalog_observed_at_ms: ?u64 = null,
    refresh_not_before_ms: ?u64 = null,
    refresh_failures: u8 = 0,
    refresh_paused: bool = false,
    refresh_pause_reason: ?RefreshPauseReason = null,
    refresh_pause_cooldown_ended_ms: ?u64 = null,
    refresh_pause_cooldown_failures: u8 = 0,
    refresh_visible: bool = false,
    refresh_schedule_failed: bool = false,
    connection_test: ?McpConnectionTest = null,
    process_observations: std.ArrayList(mcp_configuration.ProcessObservation) = .empty,
    close_warning_server_id: ?[]u8 = null,
    close_warning_source: [32]u8 = @splat(0),
    close_warning_attempt: u64 = 0,
    close_warning_serial: u64 = 0,
    configuration_apply_state: McpConfigurationApplyState = .idle,
    apply_target: ?mcp_configuration.RuntimeApplyTarget = null,
    runtime_uncertain: bool = false,
    task_references: std.ArrayList(McpTaskReference) = .empty,
    authorization_operation: ?McpAuthorizationOperation = null,
    authorization_failures: std.ArrayList(McpAuthorizationFailureRecord) = .empty,
    connection_losses: std.ArrayList(ConnectionLoss) = .empty,
    pending_reauthorizations: std.ArrayList(McpPendingReauthorization) = .empty,
    host_capabilities: McpHostCapabilities,
    committed: bool = false,

    pub fn connectionLoss(self: *const McpProductState, server_id: []const u8, source: *const [32]u8) ?*const ConnectionLoss {
        for (self.connection_losses.items) |*loss|
            if (std.mem.eql(u8, loss.server_id, server_id) and std.mem.eql(u8, &loss.source, source)) return loss;
        return null;
    }

    /// Read-only freshness observation. Queries never enqueue work; an expired
    /// admission cannot be projected as ready even if a timer or wake is lost.
    pub fn admissionFresh(self: *const McpProductState) bool {
        if (!self.committed or self.admission != .ready) return false;
        const activation = self.activation orelse return self.admission.ready.catalog_generation == null;
        if (activation.state() == .unavailable) return false;
        const selection = self.admission.ready.selection orelse return true;
        if (selection.selectedTools().len == 0) return true;
        const age_ms = activation.catalogAgeMs() orelse return false;
        for (selection.selectedTools()) |tool| {
            const binding = for (activation.serverHealth()) |server| {
                if (std.mem.eql(u8, server.id, tool.server_id)) break server.binding_identity;
            } else return false;
            const fresh = for (activation.catalogServers()) |server| {
                if (std.mem.eql(u8, &server.binding_identity, &binding))
                    break server.fresh and age_ms < server.ttl_remaining_ms;
            } else false;
            if (!fresh) return false;
        }
        return true;
    }

    pub fn deinit(self: *McpProductState) void {
        for (self.process_observations.items) |value| self.preparation.allocator.free(value.server_id);
        self.process_observations.deinit(self.preparation.allocator);
        if (self.close_warning_server_id) |id| self.preparation.allocator.free(id);
        for (self.task_references.items) |*reference| reference.deinit();
        self.task_references.deinit(self.preparation.allocator);
        if (self.authorization_operation) |*operation|
            operation.deinit(self.preparation.allocator);
        for (self.authorization_failures.items) |*failure| failure.deinit(self.preparation.allocator);
        self.authorization_failures.deinit(self.preparation.allocator);
        for (self.connection_losses.items) |loss| self.preparation.allocator.free(loss.server_id);
        self.connection_losses.deinit(self.preparation.allocator);
        for (self.pending_reauthorizations.items) |*pending| pending.deinit();
        self.pending_reauthorizations.deinit(self.preparation.allocator);
        self.admission.deinit();
        if (self.activation) |activation| activation.deinit();
        if (self.management) |*management| management.deinit();
        self.preparation.deinit();
        self.* = undefined;
    }
};

pub fn initialMcpAdmission(
    activation: ?*lifecycle.McpActivation,
    activation_failed: bool,
    management: ?*const mcp_configuration.ManagementPort,
) McpAdmissionAuthority {
    if (management) |port| {
        const inspection = port.inspect();
        if (inspection.health == .outcome_unknown) {
            discardActivationSelection(activation);
            return .{ .blocked = .persistence_outcome_unknown };
        }
        if (inspection.health != .ready) {
            discardActivationSelection(activation);
            return .{ .blocked = .management_recovery_required };
        }
        switch (inspection.runtime_alignment) {
            .restart_required => {
                discardActivationSelection(activation);
                return .{ .blocked = .pending_restart };
            },
            .unknown => {
                discardActivationSelection(activation);
                return .{ .blocked = .alignment_unknown };
            },
            .current => {},
        }
    }
    if (activation_failed) {
        discardActivationSelection(activation);
        return .{ .blocked = .activation_unavailable };
    }
    if (activation) |value| return .{ .ready = .{
        .selection = value.takeSelection(),
        .catalog_generation = value.catalogGeneration(),
    } };
    return .{ .ready = .{
        .selection = null,
        .catalog_generation = null,
    } };
}

fn discardActivationSelection(activation: ?*lifecycle.McpActivation) void {
    if (activation) |value|
        if (value.takeSelection()) |selection| selection.deinit();
}

pub fn findMcpServer(
    servers: []const mcp_configuration.ServerWire,
    id: []const u8,
) ?mcp_configuration.ServerWire {
    for (servers) |server|
        if (std.mem.eql(u8, server.id, id)) return server;
    return null;
}

/// One-shot monotonic timer used only to refresh AgentCore MCP authority
/// before its earliest advertised catalog TTL expires.
pub const McpRefreshTimer = struct {
    context: ?*anyopaque = null,
    enabled: bool = false,
    now_monotonic_ms: *const fn (?*anyopaque) ?u64 = noMcpRefreshClock,
    arm_at: *const fn (?*anyopaque, u64) bool = noMcpRefreshArm,
    cancel: *const fn (?*anyopaque) void = noMcpRefreshCancel,

    pub fn now(self: McpRefreshTimer) ?u64 {
        if (!self.enabled) return null;
        return self.now_monotonic_ms(self.context);
    }

    pub fn armAt(self: McpRefreshTimer, deadline_ms: u64) bool {
        return self.enabled and self.arm_at(self.context, deadline_ms);
    }

    pub fn cancelCurrent(self: McpRefreshTimer) void {
        if (self.enabled) self.cancel(self.context);
    }
};

fn noMcpRefreshClock(_: ?*anyopaque) ?u64 {
    return null;
}

fn noMcpRefreshArm(_: ?*anyopaque, _: u64) bool {
    return false;
}

fn noMcpRefreshCancel(_: ?*anyopaque) void {}

pub fn mcpRefreshDelayMs(servers: []const lifecycle.McpCatalogServer) ?u64 {
    var earliest_ttl_ms: ?u64 = null;
    for (servers) |server| {
        if (!server.fresh or server.ttl_remaining_ms == 0)
            continue;
        earliest_ttl_ms = if (earliest_ttl_ms) |current|
            @min(current, server.ttl_remaining_ms)
        else
            server.ttl_remaining_ms;
    }
    const ttl_ms = earliest_ttl_ms orelse return null;
    const lead_ms = @min(ttl_ms / 4, 5_000);
    return ttl_ms - lead_ms;
}

pub fn mcpRefreshDeadlineMs(
    servers: []const lifecycle.McpCatalogServer,
    observed_at_ms: ?u64,
) ?u64 {
    const observed = observed_at_ms orelse return null;
    const delay = mcpRefreshDelayMs(servers) orelse return null;
    return std.math.add(u64, observed, delay) catch null;
}

test "MCP refresh timer uses earliest safe fresh catalog TTL" {
    const servers = [_]lifecycle.McpCatalogServer{
        .{
            .binding_identity = [_]u8{1} ** 32,
            .namespace = "slow",
            .fresh = true,
            .ttl_remaining_ms = 60_000,
            .tool_offset = 0,
            .tool_count = 1,
        },
        .{
            .binding_identity = [_]u8{2} ** 32,
            .namespace = "fast",
            .fresh = true,
            .ttl_remaining_ms = 40_000,
            .tool_offset = 1,
            .tool_count = 1,
        },
        .{
            .binding_identity = [_]u8{3} ** 32,
            .namespace = "short",
            .fresh = true,
            .ttl_remaining_ms = 30_000,
            .tool_offset = 2,
            .tool_count = 1,
        },
        .{
            .binding_identity = [_]u8{4} ** 32,
            .namespace = "stale",
            .fresh = false,
            .ttl_remaining_ms = 1,
            .tool_offset = 3,
            .tool_count = 0,
        },
    };
    try std.testing.expectEqual(@as(?u64, 25_000), mcpRefreshDelayMs(&servers));
    try std.testing.expectEqual(
        @as(?u64, 125_000),
        mcpRefreshDeadlineMs(&servers, 100_000),
    );
    try std.testing.expectEqual(
        @as(?u64, 25_000),
        mcpRefreshDelayMs(&.{ servers[2], servers[3] }),
    );
}

test "MCP refresh deadlines retain short TTL and reject missing clocks or overflow" {
    var server: lifecycle.McpCatalogServer = .{
        .binding_identity = @splat(1),
        .namespace = "short",
        .fresh = true,
        .ttl_remaining_ms = 1,
        .tool_offset = 0,
        .tool_count = 1,
    };
    try std.testing.expectEqual(@as(?u64, 1), mcpRefreshDelayMs(&.{server}));
    try std.testing.expectEqual(@as(?u64, 101), mcpRefreshDeadlineMs(&.{server}, 100));
    try std.testing.expectEqual(@as(?u64, null), mcpRefreshDeadlineMs(&.{server}, null));
    try std.testing.expectEqual(@as(?u64, null), mcpRefreshDeadlineMs(&.{server}, std.math.maxInt(u64)));
    server.ttl_remaining_ms = 0;
    try std.testing.expectEqual(@as(?u64, null), mcpRefreshDelayMs(&.{server}));
}

test "MCP membership digest ignores order and follows each server's source version" {
    const servers_json =
        \\[{"id":"files","namespace":"files","display_name":"Files","enabled":true,"negotiation":"modern_only","timeout_ms":2000,"transport":{"kind":"streamable_http","url":"https://files.example.test/mcp","headers":[]},"auth":{"kind":"none","oauth":null},"connection_approval":{"fingerprint":"fixture"},"tools":["read","write"]},
        \\ {"id":"search","namespace":"search","display_name":"Search","enabled":true,"negotiation":"modern_only","timeout_ms":2000,"transport":{"kind":"streamable_http","url":"https://search.example.test/mcp","headers":[]},"auth":{"kind":"none","oauth":null},"connection_approval":{"fingerprint":"fixture"},"tools":["query"]}]
    ;
    const parsed = try std.json.parseFromSlice([]mcp_configuration.ServerWire, std.testing.allocator, servers_json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const catalog = lifecycle.mcp.catalog;
    const forward_tools = [_]lifecycle.McpActivationTool{ .{ .server_id = "files", .name = "read" }, .{ .server_id = "search", .name = "query" } };
    const reverse_tools = [_]lifecycle.McpActivationTool{ forward_tools[1], forward_tools[0] };
    const forward = try catalog.selectionFromWire(std.testing.allocator, .{ .owner_id = 1, .generation = 1, .selectors = &.{}, .published_tools = &forward_tools });
    defer forward.deinit();
    const reverse = try catalog.selectionFromWire(std.testing.allocator, .{ .owner_id = 1, .generation = 2, .selectors = &.{}, .published_tools = &reverse_tools });
    defer reverse.deinit();
    const empty = try catalog.selectionFromWire(std.testing.allocator, .{ .owner_id = 1, .generation = 1, .selectors = &.{}, .published_tools = &.{} });
    defer empty.deinit();

    const digest = try mcpMembershipDigest(std.testing.allocator, forward, parsed.value);
    // Order and catalog generation are not membership.
    try std.testing.expectEqualSlices(u8, &digest, &try mcpMembershipDigest(std.testing.allocator, reverse, parsed.value));
    // Null and empty both give a Session no MCP tool.
    try std.testing.expectEqualSlices(u8, &emptyMcpMembershipDigest(), &try mcpMembershipDigest(std.testing.allocator, null, parsed.value));
    try std.testing.expectEqualSlices(u8, &emptyMcpMembershipDigest(), &try mcpMembershipDigest(std.testing.allocator, empty, parsed.value));
    try std.testing.expect(!std.mem.eql(u8, &digest, &emptyMcpMembershipDigest()));
    // A source edit keeps every name and still changes the membership.
    var edited = [_]mcp_configuration.ServerWire{ parsed.value[0], parsed.value[1] };
    edited[1].transport.url = "https://search.example.test/v2/mcp";
    try std.testing.expect(!std.mem.eql(u8, &digest, &try mcpMembershipDigest(std.testing.allocator, forward, &edited)));
    // A selected server the applied registry does not know fails closed.
    try std.testing.expectError(error.InvalidMcpSelection, mcpMembershipDigest(std.testing.allocator, forward, parsed.value[0..1]));
}

test "MCP membership keeps what the user configures, however reachable its server is" {
    const servers_json =
        \\[{"id":"files","namespace":"files","display_name":"Files","enabled":true,"negotiation":"modern_only","timeout_ms":2000,"transport":{"kind":"streamable_http","url":"https://files.example.test/mcp","headers":[]},"auth":{"kind":"none","oauth":null},"connection_approval":{"fingerprint":"fixture"},"tools":["read","write"]}]
    ;
    const parsed = try std.json.parseFromSlice([]mcp_configuration.ServerWire, std.testing.allocator, servers_json, .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const base = parsed.value[0];
    const read: McpTaskReference.Tool = .{ .server_id = "files", .name = "read", .fingerprint = mcp_configuration.runtimeDescriptorFingerprint(base) };
    try std.testing.expect(mcpMembershipKeeps(&.{base}, read));

    // The user's changes drop it: disabling, stopping an installation,
    // deleting, unchecking the tool, a connection no longer approved, and an
    // edited source, which is a new member.
    var disabled = base;
    disabled.enabled = false;
    try std.testing.expect(!mcpMembershipKeeps(&.{disabled}, read));
    var stopping = base;
    stopping.installation = .{ .task_id = 1, .run_id = 1, .revision = 1, .phase = .connecting, .stop_pending = true };
    try std.testing.expect(!mcpMembershipKeeps(&.{stopping}, read));
    try std.testing.expect(!mcpMembershipKeeps(&.{}, read));
    var unchecked = base;
    unchecked.tools = &.{"write"};
    try std.testing.expect(!mcpMembershipKeeps(&.{unchecked}, read));
    var unapproved = base;
    unapproved.connection_approval = null;
    try std.testing.expect(!mcpMembershipKeeps(&.{unapproved}, read));
    var edited = base;
    edited.transport.url = "https://files.example.test/v2/mcp";
    try std.testing.expect(!mcpMembershipKeeps(&.{edited}, read));

    // Whether its OAuth grant can be used right now is availability: a grant
    // being renewed, or one the server refused until the user signs in
    // again, keeps the consent the tool was selected under.
    var oauth = base;
    oauth.auth = .{ .kind = "oauth", .oauth = .{
        .status = "ready",
        .registration = .{ .kind = "dynamic_registration", .issuer = "https://issuer.example.test", .client_id = "client", .token_endpoint_auth_method = "none", .client_credential_revision = 1, .client_secret_ref = null },
        .consent = .{ .epoch = 1, .fingerprint = "consent", .resource = "https://files.example.test/mcp", .issuer = "https://issuer.example.test", .scopes = &.{}, .redirect_uri = "http://127.0.0.1/callback", .client_credential_revision = 1 },
        .grant = .{ .consent_epoch = 1, .token_revision = 1, .access_token_ref = "access", .refresh_token_ref = "refresh", .expires_at_unix_ms = null },
    } };
    const oauth_read: McpTaskReference.Tool = .{ .server_id = "files", .name = "read", .fingerprint = mcp_configuration.runtimeDescriptorFingerprint(oauth) };
    try std.testing.expect(mcpMembershipKeeps(&.{oauth}, oauth_read));
    var reauth = oauth;
    var reauth_oauth = oauth.auth.oauth.?;
    reauth_oauth.status = "reauth_required";
    reauth_oauth.grant = null;
    reauth.auth.oauth = reauth_oauth;
    try std.testing.expect(mcpMembershipKeeps(&.{reauth}, oauth_read));
    // Signing in again opens a new consent: a new member.
    var signed_in = oauth;
    var signed_in_oauth = oauth.auth.oauth.?;
    signed_in_oauth.consent.?.epoch = 2;
    signed_in.auth.oauth = signed_in_oauth;
    try std.testing.expect(!mcpMembershipKeeps(&.{signed_in}, oauth_read));
}
