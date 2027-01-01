//! Scoped Application capabilities exposed by the Product Control owner.
//! The opaque context deliberately makes the owner type unreachable to
//! coordinators; these values are callback-scoped and must not enter jobs.

const std = @import("std");
const agent = @import("metawork_agent_contract");
const account = @import("metawork_account_contract");
const models_contract = @import("metawork_product_models_contract");
const models_ports = @import("product_models_ports");
const product_schedule = @import("metawork_product_schedule");
const product_task = @import("metawork_product_task");
const workspace = @import("metawork_product_workspace");
const mcp = @import("metawork_product_mcp");
const knowledge = @import("metawork_product_knowledge");
const mcp_contract = mcp.contract;

/// What an MCP management or OAuth operation can fail with, closed: MCP's
/// own errors and its configuration's. A coordinator branches only on these
/// names; no other aggregate's error reaches it through these ports.
pub const McpManagementError = mcp.Error || mcp_contract.Error;

/// One committed Account revision delivered to Product Control. Model
/// availability is owned and delivered independently by Models.
pub const AccountCommit = struct {
    fact: account.AccountFact,
    /// An access token was installed or ended. Product inspects what its
    /// visitor lends from now on; no token is handed over here.
    token_changed: bool = false,
    /// The person signed out: what runs on their Metask login stops.
    logged_out: bool = false,

    pub fn assertValid(self: AccountCommit) void {
        account.validateFact(self.fact) catch
            @panic("Account commit sink received an invalid Account fact");
    }
};

/// Narrow no-fail sink for a committed Account revision. No model catalog,
/// selection, source candidate, or credential crosses this identity boundary.
/// The coordinator settles after everything that follows the commit did.
pub const AccountCommitSink = struct {
    context: *anyopaque,
    commit_fn: *const fn (*anyopaque, AccountCommit) void,
    settle_fn: *const fn (*anyopaque) void,

    pub fn commitNoFail(self: AccountCommitSink, commit: AccountCommit) void {
        commit.assertValid();
        self.commit_fn(self.context, commit);
    }

    /// Rearms scheduled work against the new facts and publishes them: after a
    /// commit, or when only time changed what Account answers.
    pub fn settleNoFail(self: AccountCommitSink) void {
        self.settle_fn(self.context);
    }
};

/// Application-facing capability for Models lifecycle and effects. Product
/// Control keeps registry/default-selection transactions behind these calls.
pub const ModelsManagement = struct {
    context: *anyopaque,
    prepare_media_candidate_fn: *const fn (*anyopaque, models_contract.MediaKind) models_contract.MediaPreparation,
    start_custom_providers_fn: *const fn (*anyopaque, models_ports.Files, models_ports.CredentialVault) anyerror!void,
    start_custom_providers_unavailable_fn: *const fn (*anyopaque) void,
    stop_custom_providers_fn: *const fn (*anyopaque) void,
    create_custom_provider_fn: *const fn (*anyopaque, []const u8, models_contract.CustomProviderSpec) models_contract.CommandResult,
    create_builtin_provider_fn: *const fn (*anyopaque, []const u8, models_contract.BuiltinProviderId, []const u8, ?models_contract.CustomModelInput) models_contract.CommandResult,
    update_builtin_provider_base_url_fn: *const fn (*anyopaque, models_contract.CustomProviderSelectionCommand, []const u8) models_contract.CommandResult,
    replace_custom_provider_credential_fn: *const fn (*anyopaque, []const u8, models_contract.CustomProviderSelectionCommand) models_contract.CommandResult,
    submit_custom_provider_fn: *const fn (*anyopaque, models_contract.CustomProviderCommand) models_contract.CommandResult,
    begin_custom_provider_probe_fn: *const fn (*anyopaque, models_contract.CustomModelTestCommand) models_contract.Preparation,
    complete_custom_model_test_fn: *const fn (*anyopaque, models_contract.CustomModelTestCommand, models_contract.CustomModelTestResult) models_contract.CommandResult,
    follow_metask_principal_fn: *const fn (*anyopaque, ?[]const u8, u64) models_contract.MetaskFollow,
    set_metask_catalog_active_fn: *const fn (*anyopaque, bool) void,
    metask_catalog_next_fn: *const fn (*anyopaque) ?u64,
    metask_catalog_due_fn: *const fn (*anyopaque, u64) bool,
    begin_metask_catalog_request_fn: *const fn (*anyopaque, models_contract.CatalogRequestKind, models_contract.CatalogCredential, u64) models_contract.CatalogRequestStart,
    join_metask_catalog_request_fn: *const fn (*anyopaque) bool,
    complete_metask_catalog_request_fn: *const fn (*anyopaque, u64, *models_ports.OwnedCatalogCompletion, u64) bool,
    fail_metask_catalog_request_fn: *const fn (*anyopaque, u64, models_contract.CatalogFailure, u64) bool,
    record_menu_read_failure_fn: *const fn (*anyopaque, models_contract.MenuFact, models_contract.CatalogFailure) void,
    pub fn prepareMediaCandidate(self: ModelsManagement, kind: models_contract.MediaKind) models_contract.MediaPreparation {
        return self.prepare_media_candidate_fn(self.context, kind);
    }
    pub fn startCustomProviders(self: ModelsManagement, files: models_ports.Files, vault: models_ports.CredentialVault) anyerror!void {
        try self.start_custom_providers_fn(self.context, files, vault);
    }
    pub fn startCustomProvidersUnavailable(self: ModelsManagement) void {
        self.start_custom_providers_unavailable_fn(self.context);
    }
    pub fn stopCustomProviders(self: ModelsManagement) void {
        self.stop_custom_providers_fn(self.context);
    }
    pub fn createCustomProviderWithCredential(self: ModelsManagement, secret: []const u8, spec: models_contract.CustomProviderSpec) models_contract.CommandResult {
        return self.create_custom_provider_fn(self.context, secret, spec);
    }
    pub fn createBuiltinProviderWithCredential(self: ModelsManagement, secret: []const u8, provider_id: models_contract.BuiltinProviderId, base_url: []const u8, initial_model: ?models_contract.CustomModelInput) models_contract.CommandResult {
        return self.create_builtin_provider_fn(self.context, secret, provider_id, base_url, initial_model);
    }
    pub fn updateBuiltinProviderBaseUrl(self: ModelsManagement, selection: models_contract.CustomProviderSelectionCommand, base_url: []const u8) models_contract.CommandResult {
        return self.update_builtin_provider_base_url_fn(self.context, selection, base_url);
    }
    pub fn replaceCustomProviderCredential(self: ModelsManagement, secret: []const u8, selection: models_contract.CustomProviderSelectionCommand) models_contract.CommandResult {
        return self.replace_custom_provider_credential_fn(self.context, secret, selection);
    }
    pub fn submitCustomProviderCommand(self: ModelsManagement, command: models_contract.CustomProviderCommand) models_contract.CommandResult {
        return self.submit_custom_provider_fn(self.context, command);
    }
    pub fn beginCustomProviderProbe(self: ModelsManagement, command: models_contract.CustomModelTestCommand) models_contract.Preparation {
        return self.begin_custom_provider_probe_fn(self.context, command);
    }
    pub fn completeCustomModelTest(self: ModelsManagement, command: models_contract.CustomModelTestCommand, result: models_contract.CustomModelTestResult) models_contract.CommandResult {
        return self.complete_custom_model_test_fn(self.context, command, result);
    }
    /// The account an Account publication leaves, by its principal; null
    /// when none is signed in.
    pub fn followMetaskPrincipal(self: ModelsManagement, principal_ref: ?[]const u8, generation: u64) models_contract.MetaskFollow {
        return self.follow_metask_principal_fn(self.context, principal_ref, generation);
    }
    pub fn setMetaskCatalogActive(self: ModelsManagement, active: bool) void {
        self.set_metask_catalog_active_fn(self.context, active);
    }
    /// When Models wants the next catalog request; the Application only
    /// arms a timer for it.
    pub fn metaskCatalogNext(self: ModelsManagement) ?u64 {
        return self.metask_catalog_next_fn(self.context);
    }
    pub fn metaskCatalogDue(self: ModelsManagement, now_ms: u64) bool {
        return self.metask_catalog_due_fn(self.context, now_ms);
    }
    pub fn beginMetaskCatalogRequest(self: ModelsManagement, kind: models_contract.CatalogRequestKind, credential: models_contract.CatalogCredential, now_ms: u64) models_contract.CatalogRequestStart {
        return self.begin_metask_catalog_request_fn(self.context, kind, credential, now_ms);
    }
    pub fn joinMetaskCatalogRequest(self: ModelsManagement) bool {
        return self.join_metask_catalog_request_fn(self.context);
    }
    pub fn completeMetaskCatalogRequest(self: ModelsManagement, id: u64, completion: *models_ports.OwnedCatalogCompletion, now_ms: u64) bool {
        return self.complete_metask_catalog_request_fn(self.context, id, completion, now_ms);
    }
    pub fn failMetaskCatalogRequest(self: ModelsManagement, id: u64, failure: models_contract.CatalogFailure, now_ms: u64) bool {
        return self.fail_metask_catalog_request_fn(self.context, id, failure, now_ms);
    }
    pub fn recordMenuReadFailure(self: ModelsManagement, fact: models_contract.MenuFact, failure: models_contract.CatalogFailure) void {
        self.record_menu_read_failure_fn(self.context, fact, failure);
    }
};

/// Account-only handoff to what was admitted before: the current token by its
/// generation, and later its end. Both are lent for the call.
pub const MetaskCredentialRenewal = struct {
    context: *anyopaque,
    renew_fn: *const fn (*anyopaque, u64, []const u8) void,
    needs_fn: *const fn (*anyopaque, u64) bool,
    waits_fn: *const fn (*anyopaque, u64) bool,
    holds_fn: *const fn (*anyopaque) bool,
    retire_fn: *const fn (*anyopaque, []const u8) void,

    pub fn renew(self: MetaskCredentialRenewal, generation: u64, credential: []const u8) void {
        self.renew_fn(self.context, generation, credential);
    }

    /// Nothing accepts this token any more, and nothing inspects it once this
    /// returns.
    pub fn retire(self: MetaskCredentialRenewal, credential: []const u8) void {
        self.retire_fn(self.context, credential);
    }

    pub fn needs(self: MetaskCredentialRenewal, generation: u64) bool {
        return self.needs_fn(self.context, generation);
    }

    /// A message waits for the attempt that ends this epoch.
    pub fn waits(self: MetaskCredentialRenewal, epoch: u64) bool {
        return self.waits_fn(self.context, epoch);
    }

    /// A Run uses a Metask credential now: its model, or an image or a video
    /// it makes.
    pub fn holds(self: MetaskCredentialRenewal) bool {
        return self.holds_fn(self.context);
    }
};

/// Main-thread admission call only. The returned owned value contains no
/// mutable aggregate pointer; only the scoped effect owner is retained.
pub const ImageRunPreparation = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, workspace.TaskAuthority) ?product_task.OwnedImageExecution,

    pub fn prepare(self: ImageRunPreparation, authority: workspace.TaskAuthority) ?product_task.OwnedImageExecution {
        return self.prepare_fn(self.context, authority);
    }
};

/// Main-thread preparation of one Run-owned effect whose generation is a job
/// of the gateway's, a video's or an audio file's, for the Workspace.
pub const MediaJobPreparation = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, workspace.TaskAuthority) ?product_task.OwnedMediaJobExecution,

    pub fn prepare(self: MediaJobPreparation, authority: workspace.TaskAuthority) ?product_task.OwnedMediaJobExecution {
        return self.prepare_fn(self.context, authority);
    }
};

/// What fetching the file of a job a Run left behind goes through, with the
/// credential of the moment it was prepared.
pub const MediaFetch = struct {
    input: agent.MediaJobInput,
    credential_generation: u64,
    context: *anyopaque,
    release_fn: *const fn (*anyopaque) void,

    pub fn deinit(self: *MediaFetch) void {
        self.release_fn(self.context);
        self.* = undefined;
    }
};

/// Main-thread preparation of one such fetch. Null while nobody is signed in.
pub const MediaFetchPreparation = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, agent.MediaJobKind, workspace.TaskAuthority) ?MediaFetch,

    pub fn prepare(self: MediaFetchPreparation, kind: agent.MediaJobKind, authority: workspace.TaskAuthority) ?MediaFetch {
        return self.prepare_fn(self.context, kind, authority);
    }
};

/// A frozen Workspace root checked away from the main thread before asking
/// the gateway about an ended Run's media. The owner may outlive shutdown if
/// an OS call on a disconnected volume does not return.
pub const MediaWorkspaceState = enum { ready, missing, unwritable, unknown };

pub const MediaWorkspaceProbe = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque) MediaWorkspaceState,
    release_fn: *const fn (*anyopaque) void,

    pub fn check(self: MediaWorkspaceProbe) MediaWorkspaceState {
        return self.check_fn(self.context);
    }

    pub fn deinit(self: *MediaWorkspaceProbe) void {
        self.release_fn(self.context);
        self.* = undefined;
    }
};

pub const MediaWorkspaceProbePreparation = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, workspace.TaskAuthority) ?MediaWorkspaceProbe,

    pub fn prepare(self: MediaWorkspaceProbePreparation, authority: workspace.TaskAuthority) ?MediaWorkspaceProbe {
        return self.prepare_fn(self.context, authority);
    }
};

/// Main-thread preparation only; the result retains one frozen file effect.
pub const FileDeliveryPreparation = struct {
    context: *anyopaque,
    prepare_fn: *const fn (*anyopaque, workspace.TaskAuthority) ?product_task.OwnedFileDelivery,
    validate_path_fn: ?*const fn ([]const u8) error{InvalidOutputPath}!void = null,

    pub fn prepare(self: FileDeliveryPreparation, authority: workspace.TaskAuthority) ?product_task.OwnedFileDelivery {
        return self.prepare_fn(self.context, authority);
    }
};

/// Carries out a Run's search of a knowledge space.
pub const KnowledgeSearch = struct {
    context: *anyopaque,
    /// On the thread of the Run's call, which waits for it: for `account`, the
    /// one signed in when the Run began. What it finds is in the allocator.
    search_fn: *const fn (*anyopaque, std.mem.Allocator, account: []const u8, knowledge.search.Query, *agent.CompletionCancellation) agent.search_knowledge.Outcome,
};

pub const AgentEventConsumer = struct {
    context: *anyopaque,
    drain_fn: *const fn (*anyopaque) anyerror!void,

    pub fn drainAgentEvents(self: AgentEventConsumer) anyerror!void {
        return self.drain_fn(self.context);
    }
};

pub const McpInstallIngress = struct { id: u64, task_id: u64, run_id: u64, json: []const u8 };
/// Main-thread borrow, invalidated by the next Product mutation.
pub const McpInstallObservation = mcp.InstallationObservation;

pub const McpManagementPort = struct {
    commit_http_draft_fn: *const fn (*anyopaque, u64, *mcp_contract.MutationPreparation) McpManagementError!mcp_contract.CreateResult,
    context: *anyopaque,
    installation_request_fn: *const fn (*anyopaque) ?McpInstallIngress,
    start_installation_fn: *const fn (*anyopaque, u64) McpManagementError!mcp_contract.CreateResult,
    observe_installation_fn: *const fn (*anyopaque, ?[]const u8) ?McpInstallObservation,
    update_installation_fn: *const fn (*anyopaque, u64, mcp_contract.InstallationUpdate) McpManagementError!mcp_contract.ManagementOutcome,
    capture_installation_fn: *const fn (*anyopaque, u64, []const u8, []const u8, []u8) McpManagementError!mcp_contract.ManagementOutcome,
    finish_installation_fn: *const fn (*anyopaque, []const u8, u64, u32) McpManagementError!mcp_contract.ManagementOutcome,
    cancel_installation_fn: *const fn (*anyopaque, []const u8, u64) McpManagementError!mcp_contract.ManagementOutcome,
    release_installation_fn: *const fn (*anyopaque, u64, bool) void,
    observe_process_fn: *const fn (*anyopaque, mcp_contract.ProcessObservation) McpManagementError!bool,
    observe_connection_loss_fn: *const fn (*anyopaque, []const u8, [32]u8) McpManagementError!bool,
    inspect_fn: *const fn (*anyopaque) ?mcp_contract.ManagementInspection,
    write_desired_fn: *const fn (*anyopaque, u64, []u8) McpManagementError![]const u8,
    begin_connection_test_fn: *const fn (*anyopaque, []const u8) McpManagementError!void,
    complete_connection_test_fn: *const fn (*anyopaque, []const u8, mcp.McpConnectionTestResult) void,
    begin_apply_fn: *const fn (*anyopaque, u64) McpManagementError!void,
    prepare_apply_fn: *const fn (*anyopaque, u64, mcp_contract.RuntimeApplyIntent) McpManagementError!?mcp_contract.RuntimeApplyStep,
    complete_apply_fn: *const fn (*anyopaque, u64, *mcp_contract.Preparation, *mcp_contract.RuntimeManifest, ?*agent.McpActivation, ?*agent.McpSelection, bool) bool,
    fail_apply_fn: *const fn (*anyopaque, u64, mcp_contract.RuntimeApplyFailure) void,
    authorization_operation_fn: *const fn (*anyopaque) ?mcp.McpAuthorizationOperationView,
    begin_authorization_fn: *const fn (*anyopaque, u64, []const u8) McpManagementError!?mcp.McpAuthorizationStart,
    advance_authorization_fn: *const fn (*anyopaque, []const u8, mcp.McpAuthorizationPhase) bool,
    finish_authorization_fn: *const fn (*anyopaque, []const u8, ?mcp.McpAuthorizationFailure) bool,
    write_approval_fn: *const fn (*anyopaque, u64, []const u8, []u8) McpManagementError![]const u8,
    approve_connection_fn: *const fn (*anyopaque, u64, mcp_contract.ApproveConnectionInput) McpManagementError!mcp_contract.ManagementOutcome,
    validate_secret_capture_fn: *const fn (*anyopaque, u64, []const u8, mcp.McpSecretCaptureTarget) McpManagementError!void,
    capture_static_secret_fn: *const fn (*anyopaque, u64, mcp_contract.CaptureStaticSecretInput) McpManagementError!mcp_contract.ManagementOutcome,
    capture_oauth_client_secret_fn: *const fn (*anyopaque, u64, mcp_contract.CaptureOauthClientSecretInput) McpManagementError!mcp_contract.ManagementOutcome,
    capture_oauth_resource_fn: *const fn (*anyopaque, u64, mcp_contract.CaptureOauthResourceInput) McpManagementError!mcp_contract.CaptureOauthResourceResult,
    begin_dynamic_registration_fn: *const fn (*anyopaque, mcp_contract.OauthConsentInput) McpManagementError!mcp.McpOauthOperationBeginOutcome,
    complete_dynamic_registration_fn: *const fn (*anyopaque, mcp_contract.CompleteDynamicRegistrationInput) McpManagementError!mcp_contract.ManagementOutcome,
    begin_code_exchange_fn: *const fn (*anyopaque, []const u8) McpManagementError!mcp.McpOauthCodeExchangeBeginOutcome,
    complete_code_exchange_fn: *const fn (*anyopaque, mcp_contract.CompleteCodeExchangeInput) McpManagementError!mcp_contract.ManagementOutcome,
    authorize_oauth_fn: *const fn (*anyopaque, mcp.McpOauthAuthorizationPlan) McpManagementError!mcp.McpOauthAuthorizationOutcome,
    clear_oauth_operation_fn: *const fn (*anyopaque, []const u8) McpManagementError!mcp_contract.ManagementOutcome,
    recover_oauth_operation_fn: *const fn (*anyopaque, []const u8) McpManagementError!mcp_contract.ManagementOutcome,

    pub fn pendingInstallation(self: @This()) ?McpInstallIngress {
        return self.installation_request_fn(self.context);
    }
    /// Starts the pending installation `id`: a new server, or the repair of
    /// the failed server of its name, which Product determines.
    pub fn startInstallation(self: @This(), id: u64) !mcp_contract.CreateResult {
        return self.start_installation_fn(self.context, id);
    }
    pub fn installation(self: @This(), server_id: ?[]const u8) ?McpInstallObservation {
        return self.observe_installation_fn(self.context, server_id);
    }
    pub fn updateInstallation(self: @This(), generation: u64, input: mcp_contract.InstallationUpdate) !mcp_contract.ManagementOutcome {
        return self.update_installation_fn(self.context, generation, input);
    }
    pub fn captureInstallation(self: @This(), generation: u64, server_id: []const u8, name: []const u8, secret: []u8) !mcp_contract.ManagementOutcome {
        return self.capture_installation_fn(self.context, generation, server_id, name, secret);
    }
    pub fn finishInstallation(self: @This(), server_id: []const u8, revision: u64, elapsed: u32) !mcp_contract.ManagementOutcome {
        return self.finish_installation_fn(self.context, server_id, revision, elapsed);
    }
    pub fn cancelInstallation(self: @This(), server_id: []const u8, revision: u64) !mcp_contract.ManagementOutcome {
        return self.cancel_installation_fn(self.context, server_id, revision);
    }
    /// Ends the pending installation `id`; `started` says the coordinator
    /// started it, so its Run is not told it was not carried out.
    pub fn releaseInstallation(self: @This(), id: u64, started: bool) void {
        self.release_installation_fn(self.context, id, started);
    }

    pub fn observeMcpProcess(self: McpManagementPort, observation: mcp_contract.ProcessObservation) !bool {
        return self.observe_process_fn(self.context, observation);
    }
    pub fn observeMcpConnectionLoss(self: McpManagementPort, server_id: []const u8, source: [32]u8) !bool {
        return self.observe_connection_loss_fn(self.context, server_id, source);
    }
    pub fn inspectMcpDesiredConfiguration(self: McpManagementPort) ?mcp_contract.ManagementInspection {
        return self.inspect_fn(self.context);
    }
    pub fn writeMcpDesiredConfiguration(self: McpManagementPort, generation: u64, output: []u8) McpManagementError![]const u8 {
        return self.write_desired_fn(self.context, generation, output);
    }
    pub fn beginMcpConnectionTest(self: McpManagementPort, server_id: []const u8) McpManagementError!void {
        return self.begin_connection_test_fn(self.context, server_id);
    }
    pub fn completeMcpConnectionTest(self: McpManagementPort, server_id: []const u8, result: mcp.McpConnectionTestResult) void {
        self.complete_connection_test_fn(self.context, server_id, result);
    }
    pub fn beginMcpConfigurationApply(self: McpManagementPort, generation: u64) McpManagementError!void {
        return self.begin_apply_fn(self.context, generation);
    }
    pub fn prepareMcpConfigurationStep(self: McpManagementPort, generation: u64, intent: mcp_contract.RuntimeApplyIntent) McpManagementError!?mcp_contract.RuntimeApplyStep {
        return self.prepare_apply_fn(self.context, generation, intent);
    }
    pub fn completeMcpConfigurationApply(self: McpManagementPort, generation: u64, preparation: *mcp_contract.Preparation, manifest: *mcp_contract.RuntimeManifest, activation: ?*agent.McpActivation, selection: ?*agent.McpSelection, activation_failed: bool) bool {
        return self.complete_apply_fn(self.context, generation, preparation, manifest, activation, selection, activation_failed);
    }
    pub fn failMcpConfigurationApply(self: McpManagementPort, generation: u64, reason: mcp_contract.RuntimeApplyFailure) void {
        self.fail_apply_fn(self.context, generation, reason);
    }
    pub fn mcpAuthorizationOperation(self: McpManagementPort) ?mcp.McpAuthorizationOperationView {
        return self.authorization_operation_fn(self.context);
    }
    pub fn beginMcpAuthorization(self: McpManagementPort, generation: u64, server_id: []const u8) McpManagementError!?mcp.McpAuthorizationStart {
        return self.begin_authorization_fn(self.context, generation, server_id);
    }
    pub fn advanceMcpAuthorization(self: McpManagementPort, operation_id: []const u8, phase: mcp.McpAuthorizationPhase) bool {
        return self.advance_authorization_fn(self.context, operation_id, phase);
    }
    /// `failure` is null when the operation produced a grant or the user
    /// cancelled it; otherwise it states the step and why it ended.
    pub fn finishMcpAuthorization(self: McpManagementPort, operation_id: []const u8, failure: ?mcp.McpAuthorizationFailure) bool {
        return self.finish_authorization_fn(self.context, operation_id, failure);
    }
    pub fn writeMcpConnectionApprovalDetails(self: McpManagementPort, generation: u64, server_id: []const u8, output: []u8) McpManagementError![]const u8 {
        return self.write_approval_fn(self.context, generation, server_id, output);
    }
    pub fn approveMcpConnection(self: McpManagementPort, generation: u64, input: mcp_contract.ApproveConnectionInput) McpManagementError!mcp_contract.ManagementOutcome {
        return self.approve_connection_fn(self.context, generation, input);
    }
    pub fn validateMcpSecretCapture(self: McpManagementPort, generation: u64, server_id: []const u8, target: mcp.McpSecretCaptureTarget) McpManagementError!void {
        return self.validate_secret_capture_fn(self.context, generation, server_id, target);
    }
    pub fn captureMcpStaticSecret(self: McpManagementPort, generation: u64, input: mcp_contract.CaptureStaticSecretInput) McpManagementError!mcp_contract.ManagementOutcome {
        return self.capture_static_secret_fn(self.context, generation, input);
    }
    pub fn captureMcpOauthClientSecret(self: McpManagementPort, generation: u64, input: mcp_contract.CaptureOauthClientSecretInput) McpManagementError!mcp_contract.ManagementOutcome {
        return self.capture_oauth_client_secret_fn(self.context, generation, input);
    }
    pub fn captureMcpOauthResource(self: McpManagementPort, generation: u64, input: mcp_contract.CaptureOauthResourceInput) McpManagementError!mcp_contract.CaptureOauthResourceResult {
        return self.capture_oauth_resource_fn(self.context, generation, input);
    }
    pub fn beginMcpOauthDynamicRegistration(self: McpManagementPort, input: mcp_contract.OauthConsentInput) McpManagementError!mcp.McpOauthOperationBeginOutcome {
        return self.begin_dynamic_registration_fn(self.context, input);
    }
    pub fn completeMcpOauthDynamicRegistration(self: McpManagementPort, input: mcp_contract.CompleteDynamicRegistrationInput) McpManagementError!mcp_contract.ManagementOutcome {
        return self.complete_dynamic_registration_fn(self.context, input);
    }
    pub fn beginMcpOauthCodeExchange(self: McpManagementPort, server_id: []const u8) McpManagementError!mcp.McpOauthCodeExchangeBeginOutcome {
        return self.begin_code_exchange_fn(self.context, server_id);
    }
    pub fn completeMcpOauthCodeExchange(self: McpManagementPort, input: mcp_contract.CompleteCodeExchangeInput) McpManagementError!mcp_contract.ManagementOutcome {
        return self.complete_code_exchange_fn(self.context, input);
    }
    pub fn authorizeMcpOauth(self: McpManagementPort, plan: mcp.McpOauthAuthorizationPlan) McpManagementError!mcp.McpOauthAuthorizationOutcome {
        return self.authorize_oauth_fn(self.context, plan);
    }
    pub fn clearMcpOauthOperation(self: McpManagementPort, operation_id: []const u8) McpManagementError!mcp_contract.ManagementOutcome {
        return self.clear_oauth_operation_fn(self.context, operation_id);
    }
    pub fn recoverMcpOauthOperation(self: McpManagementPort, operation_id: []const u8) McpManagementError!mcp_contract.ManagementOutcome {
        return self.recover_oauth_operation_fn(self.context, operation_id);
    }
};

pub const McpOauthPort = struct {
    context: *anyopaque,
    next_expiry_fn: *const fn (*anyopaque) ?mcp.McpOauthExpiry,
    begin_refresh_fn: *const fn (*anyopaque, []const u8) McpManagementError!mcp.McpOauthRefreshBeginOutcome,
    complete_refresh_fn: *const fn (*anyopaque, mcp_contract.CompleteRefreshInput, mcp.McpOauthRuntimeCommit) McpManagementError!mcp_contract.ManagementOutcome,
    require_reauthorization_fn: *const fn (*anyopaque, mcp.McpRuntimeAuthorizationFailure) McpManagementError!mcp.McpRuntimeAuthorizationFailureOutcome,
    clear_operation_fn: *const fn (*anyopaque, []const u8) McpManagementError!mcp_contract.ManagementOutcome,
    recover_operation_fn: *const fn (*anyopaque, []const u8) McpManagementError!mcp_contract.ManagementOutcome,

    pub fn nextMcpOauthExpiry(self: McpOauthPort) ?mcp.McpOauthExpiry {
        return self.next_expiry_fn(self.context);
    }
    pub fn beginMcpOauthRefresh(self: McpOauthPort, server_id: []const u8) McpManagementError!mcp.McpOauthRefreshBeginOutcome {
        return self.begin_refresh_fn(self.context, server_id);
    }
    pub fn completeMcpOauthRefresh(self: McpOauthPort, input: mcp_contract.CompleteRefreshInput, commit: mcp.McpOauthRuntimeCommit) McpManagementError!mcp_contract.ManagementOutcome {
        return self.complete_refresh_fn(self.context, input, commit);
    }
    pub fn requireMcpOauthReauthorization(self: McpOauthPort, failure: mcp.McpRuntimeAuthorizationFailure) McpManagementError!mcp.McpRuntimeAuthorizationFailureOutcome {
        return self.require_reauthorization_fn(self.context, failure);
    }
    pub fn clearMcpOauthOperation(self: McpOauthPort, operation_id: []const u8) McpManagementError!mcp_contract.ManagementOutcome {
        return self.clear_operation_fn(self.context, operation_id);
    }
    pub fn recoverMcpOauthOperation(self: McpOauthPort, operation_id: []const u8) McpManagementError!mcp_contract.ManagementOutcome {
        return self.recover_operation_fn(self.context, operation_id);
    }
};

pub const ScheduleHost = struct {
    context: *anyopaque,
    set_background_available_fn: *const fn (*anyopaque, bool) void,

    pub fn setScheduleBackgroundAvailableNoFail(self: ScheduleHost, available: bool) void {
        self.set_background_available_fn(self.context, available);
    }
};

pub const ScheduleNotificationKind = product_schedule.NotificationKind;
pub const ScheduleNotification = product_schedule.Notification;
pub const RunNotificationKind = product_task.RunNotificationKind;
pub const RunNotification = product_task.RunNotification;

pub const McpHostOutcome = enum { saved, saved_recovery_required, stale_generation, rejected, indeterminate, cancelled, capability_unavailable };
pub const McpApproval = struct {
    pub const Result = union(enum) { confirmed, outcome: McpHostOutcome, failed: anyerror };
    pub const Start = union(enum) { started: u64, immediate: McpHostOutcome };
    pub const Completion = struct { context: *anyopaque, complete_fn: *const fn (*anyopaque, u64, Result) void };
};

/// Main-loop native dialog capability. Completion storage belongs to the caller
/// and must outlive cancellation until the native loop has stopped delivering.
pub const NativeDialog = struct {
    pub const Handle = u64;
    pub const Filter = struct { name: []const u8, extensions: []const []const u8 };
    pub const Open = struct {
        title: []const u8 = "",
        default_path: []const u8 = "",
        filters: []const Filter = &.{},
        allow_directories: bool = false,
        allow_multiple: bool = false,
    };
    pub const Save = struct { title: []const u8 = "", default_path: []const u8 = "", default_name: []const u8 = "" };
    pub const Button = enum { primary, secondary, tertiary };
    pub const Message = struct {
        title: []const u8 = "",
        message: []const u8 = "",
        informative_text: []const u8 = "",
        style: enum { info, warning, critical } = .info,
        primary_button: []const u8 = "OK",
        secondary_button: []const u8 = "",
        tertiary_button: []const u8 = "",
    };
    pub const Options = union(enum) { open: Open, save: Save, message: Message };
    pub const Files = struct { paths: []const u8, count: usize };
    pub const Result = union(enum) { files: Files, button: Button, cancelled, failed };
    pub const Completion = struct {
        context: *anyopaque,
        result_fn: *const fn (*anyopaque, u64, Result) void,
    };
};

pub const FileEffect = union(enum) {
    locate,
    reveal,
    copy_path,
    open,
    /// Shows it in a web page of the Task panel.
    page: FilePage,
};
/// Where a page stands in the window: the Renderer's own pixels, and how
/// many device pixels each of them is.
pub const PageBounds = struct { x: f64, y: f64, width: f64, height: f64, scale: f64 };
/// The page a file is shown in. Product carries it to Application unread.
pub const FilePage = struct {
    /// The Renderer's identity for the page.
    id: u64,
    bounds: PageBounds,
};
pub const FileOpenKind = product_task.FileOpenKind;
pub const RootKind = product_task.RootKind;

/// Effects on one currently authorized Workspace file. `inspect_fn` runs on the
/// worker and proves which file the name is without publishing anything;
/// `perform_fn` runs on the main loop, only after Product resolved the same
/// target again, and only once.
pub const FileEffects = struct {
    context: *anyopaque,
    /// Whether, and where, a file of this name may be opened. The one answer
    /// the projection, the admission of `open` and its effect all use.
    open_kind_fn: *const fn (*anyopaque, RootKind, []const u8) ?FileOpenKind,
    prepare_fn: *const fn (*anyopaque, root: []const u8, RootKind, relative: []const u8, FileEffect) anyerror!OwnedFileEffect,
};

/// Application's effect when a Workspace may no longer be read, because
/// Product revokes it or has deleted the Task it was made for: whatever it
/// still serves from `root` or shows of it stops before this returns. A
/// leaf: it answers nothing, cannot refuse, and never calls back into Product.
pub const WorkspaceRevocation = struct {
    context: *anyopaque,
    revoke_fn: *const fn (*anyopaque, root: []const u8) void,
};

pub const OwnedFileEffect = struct {
    context: *anyopaque,
    inspect_fn: *const fn (*anyopaque, *const std.atomic.Value(bool)) anyerror!void,
    perform_fn: *const fn (*anyopaque) anyerror!void,
    release_fn: *const fn (*anyopaque) void,

    pub fn deinit(self: *OwnedFileEffect) void {
        self.release_fn(self.context);
        self.* = undefined;
    }
};

/// Callback-scoped source identity. The Application copies this and the picker
/// selection into an owned effect before returning; no Product pointer escapes.
pub const FileSaveInput = struct {
    io: std.Io,
    workspace_root: []const u8,
    relative_path: []const u8,
};
pub const FileSave = struct {
    pub const Result = union(enum) { selected: OwnedFileSave, cancelled, failed: anyerror };
    pub const Completion = struct {
        context: *anyopaque,
        borrow_source_fn: *const fn (*anyopaque, u64) anyerror!FileSaveInput,
        complete_fn: *const fn (*anyopaque, u64, Result) void,
    };
    context: *anyopaque,
    /// Whether a file of this name can be saved at all, asked before the user
    /// is asked where to.
    validate_path_fn: *const fn ([]const u8) error{InvalidOutputPath}!void,
    begin_fn: *const fn (*anyopaque, u64, u64, []const u8, *const Completion) anyerror!u64,
    cancel_fn: *const fn (*anyopaque, u64) void,
};
/// Owned exception to the borrowed coordination ports above. Stage, publish
/// and discard run only on the worker; release runs after quiescence on main.
/// Stage/publish must close and discard resources on failure, or report cleanup.
pub const OwnedFileSave = struct {
    context: *anyopaque,
    stage_fn: *const fn (*anyopaque, *const std.atomic.Value(bool)) anyerror!void,
    publish_fn: *const fn (*anyopaque) anyerror!void,
    discard_fn: *const fn (*anyopaque) anyerror!void,
    release_fn: *const fn (*anyopaque) void,
    pub fn deinit(self: *OwnedFileSave) void {
        self.release_fn(self.context);
        self.* = undefined;
    }
};
