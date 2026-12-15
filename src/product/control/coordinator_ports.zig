//! The ports Product Control hands Application's coordinators
//! (docs/plans/product-owner-architecture.md §5.2): Account's commit sink,
//! Models management, the Agent event consumer, MCP management and OAuth,
//! and the Schedule host, each with its one-line adapters into Control.

const std = @import("std");
const control = @import("runtime.zig");
const Runtime = control.Runtime;
const control_ports = @import("metawork_product_control_ports");
const models_contract = @import("metawork_product_models_contract");
const models_ports = @import("product_models_ports");
const product_mcp = @import("metawork_product_mcp");
const mcp_configuration = product_mcp.contract;
const lifecycle = @import("metawork_agent_contract");
const McpConnectionTestOutcome = control.McpConnectionTestOutcome;
const McpAuthorizationOperationView = control.McpAuthorizationOperationView;
const McpAuthorizationStart = control.McpAuthorizationStart;
const McpAuthorizationPhase = control.McpAuthorizationPhase;
const McpAuthorizationFailure = control.McpAuthorizationFailure;
const McpSecretCaptureTarget = control.McpSecretCaptureTarget;
const McpOauthOperationBeginOutcome = control.McpOauthOperationBeginOutcome;
const McpOauthCodeExchangeBeginOutcome = control.McpOauthCodeExchangeBeginOutcome;
const McpOauthAuthorizationPlan = control.McpOauthAuthorizationPlan;
const McpOauthExpiry = control.McpOauthExpiry;
const McpOauthRefreshBeginOutcome = control.McpOauthRefreshBeginOutcome;
const McpOauthRuntimeCommit = control.McpOauthRuntimeCommit;
const McpRuntimeAuthorizationFailure = control.McpRuntimeAuthorizationFailure;
const McpOauthAuthorizationOutcome = control.McpOauthAuthorizationOutcome;
const McpRuntimeAuthorizationFailureOutcome = control.McpRuntimeAuthorizationFailureOutcome;

pub fn accountCommitSink(self: *Runtime) control_ports.AccountCommitSink {
    return .{
        .context = self,
        .commit_fn = controlCommitAccountChange,
        .settle_fn = controlSettleAccountChange,
    };
}

pub fn modelsManagement(self: *Runtime) control_ports.ModelsManagement {
    return .{
        .context = self,
        .prepare_media_candidate_fn = controlPrepareMediaCandidate,
        .start_custom_providers_fn = controlStartCustomProviders,
        .start_custom_providers_unavailable_fn = controlStartCustomProvidersUnavailable,
        .stop_custom_providers_fn = controlStopCustomProviders,
        .reset_model_store_fn = controlResetModelStore,
        .create_custom_provider_fn = controlCreateCustomProvider,
        .create_builtin_provider_fn = controlCreateBuiltinProvider,
        .update_builtin_provider_base_url_fn = controlUpdateBuiltinProviderBaseUrl,
        .replace_custom_provider_credential_fn = controlReplaceCustomProviderCredential,
        .submit_custom_provider_fn = controlSubmitCustomProvider,
        .begin_custom_provider_probe_fn = controlBeginCustomProviderProbe,
        .complete_custom_model_test_fn = controlCompleteCustomModelTest,
        .follow_metask_principal_fn = controlFollowMetaskPrincipal,
        .set_metask_catalog_active_fn = controlSetMetaskCatalogActive,
        .metask_catalog_next_fn = controlMetaskCatalogNext,
        .metask_catalog_due_fn = controlMetaskCatalogDue,
        .begin_metask_catalog_request_fn = controlBeginMetaskCatalogRequest,
        .join_metask_catalog_request_fn = controlJoinMetaskCatalogRequest,
        .complete_metask_catalog_request_fn = controlCompleteMetaskCatalogRequest,
        .fail_metask_catalog_request_fn = controlFailMetaskCatalogRequest,
    };
}

pub fn agentEventConsumer(self: *Runtime) control_ports.AgentEventConsumer {
    return .{ .context = self, .drain_fn = controlDrainAgentEvents };
}

pub fn mcpManagementPort(self: *Runtime) control_ports.McpManagementPort {
    return .{
        .context = self,
        .installation_request_fn = controlMcpInstallationRequest,
        .start_installation_fn = controlMcpStartInstallation,
        .observe_installation_fn = controlMcpObserveInstallation,
        .next_installation_retry_candidate_fn = controlMcpNextInstallationRetryCandidate,
        .update_installation_fn = controlMcpUpdateInstallation,
        .capture_installation_fn = controlMcpCaptureInstallation,
        .replace_installation_fn = controlMcpReplaceInstallation,
        .finish_installation_fn = controlMcpFinishInstallation,
        .cancel_installation_fn = controlMcpCancelInstallation,
        .release_installation_fn = controlMcpReleaseInstallation,
        .observe_process_fn = controlMcpObserveProcess,
        .observe_connection_loss_fn = controlMcpObserveConnectionLoss,
        .inspect_fn = controlMcpInspect,
        .write_desired_fn = controlMcpWriteDesired,
        .commit_http_draft_fn = Runtime.controlMcpCommitHttpDraft,
        .begin_connection_test_fn = controlMcpBeginConnectionTest,
        .complete_connection_test_fn = controlMcpCompleteConnectionTest,
        .begin_apply_fn = controlMcpBeginApply,
        .prepare_apply_fn = controlMcpPrepareApply,
        .complete_apply_fn = controlMcpCompleteApply,
        .fail_apply_fn = controlMcpFailApply,
        .authorization_operation_fn = controlMcpAuthorizationOperation,
        .begin_authorization_fn = controlMcpBeginAuthorization,
        .advance_authorization_fn = controlMcpAdvanceAuthorization,
        .finish_authorization_fn = controlMcpFinishAuthorization,
        .write_approval_fn = controlMcpWriteApproval,
        .approve_connection_fn = controlMcpApproveConnection,
        .validate_secret_capture_fn = controlMcpValidateSecretCapture,
        .capture_static_secret_fn = controlMcpCaptureStaticSecret,
        .capture_oauth_client_secret_fn = controlMcpCaptureOauthClientSecret,
        .capture_oauth_resource_fn = controlMcpCaptureOauthResource,
        .begin_dynamic_registration_fn = controlMcpBeginDynamicRegistration,
        .complete_dynamic_registration_fn = controlMcpCompleteDynamicRegistration,
        .begin_code_exchange_fn = controlMcpBeginCodeExchange,
        .complete_code_exchange_fn = controlMcpCompleteCodeExchange,
        .authorize_oauth_fn = controlMcpAuthorizeOauth,
        .clear_oauth_operation_fn = controlMcpClearOauthOperation,
        .recover_oauth_operation_fn = controlMcpRecoverOauthOperation,
    };
}

pub fn mcpOauthPort(self: *Runtime) control_ports.McpOauthPort {
    return .{
        .context = self,
        .next_expiry_fn = controlMcpNextOauthExpiry,
        .begin_refresh_fn = controlMcpBeginOauthRefresh,
        .complete_refresh_fn = controlMcpCompleteOauthRefresh,
        .require_reauthorization_fn = controlMcpRequireReauthorization,
        .clear_operation_fn = controlMcpClearOauthOperation,
        .recover_operation_fn = controlMcpRecoverOauthOperation,
    };
}

pub fn scheduleHost(self: *Runtime) control_ports.ScheduleHost {
    return .{
        .context = self,
        .set_background_available_fn = controlSetScheduleBackgroundAvailable,
    };
}

pub fn controlOwner(context: *anyopaque) *Runtime {
    return @ptrCast(@alignCast(context));
}

fn controlCommitAccountChange(
    context: *anyopaque,
    commit: control_ports.AccountCommit,
) void {
    controlOwner(context).commitAccountChangeNoFail(commit);
}
fn controlSettleAccountChange(context: *anyopaque) void {
    controlOwner(context).publishAdmissionChangesNoFail();
}
fn controlStartCustomProviders(context: *anyopaque, directory: []const u8, vault: models_ports.CredentialVault) anyerror!void {
    try controlOwner(context).startCustomProviders(directory, vault);
}
fn controlStartCustomProvidersUnavailable(context: *anyopaque) void {
    controlOwner(context).startCustomProvidersUnavailable();
}
fn controlStopCustomProviders(context: *anyopaque) void {
    controlOwner(context).stopCustomProviders();
}
fn controlResetModelStore(context: *anyopaque, expected_revision: u64) models_contract.CommandResult {
    return controlOwner(context).resetModelsStore(expected_revision);
}
fn controlPrepareMediaCandidate(context: *anyopaque, kind: models_contract.MediaKind) models_contract.MediaPreparation {
    return controlOwner(context).custom_providers.prepareMediaCandidate(kind);
}
fn controlCreateCustomProvider(context: *anyopaque, secret: []const u8, spec: models_contract.CustomProviderSpec) models_contract.CommandResult {
    return controlOwner(context).createCustomProviderWithCredential(secret, spec);
}
fn controlCreateBuiltinProvider(context: *anyopaque, secret: []const u8, provider_id: models_contract.BuiltinProviderId, base_url: []const u8, initial_model: ?models_contract.CustomModelInput) models_contract.CommandResult {
    return controlOwner(context).createBuiltinProviderWithCredential(secret, provider_id, base_url, initial_model);
}
fn controlUpdateBuiltinProviderBaseUrl(context: *anyopaque, selection: models_contract.CustomProviderSelectionCommand, base_url: []const u8) models_contract.CommandResult {
    return controlOwner(context).updateBuiltinProviderBaseUrl(selection, base_url);
}
fn controlReplaceCustomProviderCredential(context: *anyopaque, secret: []const u8, selection: models_contract.CustomProviderSelectionCommand) models_contract.CommandResult {
    return controlOwner(context).replaceCustomProviderCredential(secret, selection);
}
fn controlSubmitCustomProvider(context: *anyopaque, command: models_contract.CustomProviderCommand) models_contract.CommandResult {
    return controlOwner(context).submitCustomProviderCommand(command);
}
fn controlBeginCustomProviderProbe(context: *anyopaque, command: models_contract.CustomModelTestCommand) models_contract.Preparation {
    return controlOwner(context).beginCustomProviderProbe(command);
}
fn controlCompleteCustomModelTest(context: *anyopaque, command: models_contract.CustomModelTestCommand, succeeded: bool) models_contract.CommandResult {
    return controlOwner(context).completeCustomModelTest(command, succeeded);
}
fn controlFollowMetaskPrincipal(context: *anyopaque, principal_ref: ?[]const u8, generation: u64) models_contract.MetaskFollow {
    return controlOwner(context).followMetaskPrincipal(principal_ref, generation);
}
fn controlSetMetaskCatalogActive(context: *anyopaque, active: bool) void {
    controlOwner(context).setMetaskCatalogActive(active);
}
fn controlMetaskCatalogNext(context: *anyopaque) ?u64 {
    return controlOwner(context).metaskCatalogNext();
}
fn controlMetaskCatalogDue(context: *anyopaque, now_ms: u64) bool {
    return controlOwner(context).metaskCatalogDue(now_ms);
}
fn controlBeginMetaskCatalogRequest(context: *anyopaque, kind: models_contract.CatalogRequestKind, credential: models_contract.CatalogCredential, now_ms: u64) models_contract.CatalogRequestStart {
    return controlOwner(context).beginMetaskCatalogRequest(kind, credential, now_ms);
}
fn controlJoinMetaskCatalogRequest(context: *anyopaque) bool {
    return controlOwner(context).joinMetaskCatalogRequest();
}
fn controlCompleteMetaskCatalogRequest(context: *anyopaque, id: u64, completion: *models_ports.OwnedCatalogCompletion, now_ms: u64) bool {
    return controlOwner(context).completeMetaskCatalogRequest(id, completion, now_ms);
}
fn controlFailMetaskCatalogRequest(context: *anyopaque, id: u64, failure: models_contract.CatalogFailure, now_ms: u64) bool {
    return controlOwner(context).failMetaskCatalogRequest(id, failure, now_ms);
}
fn controlDrainAgentEvents(context: *anyopaque) anyerror!void {
    return controlOwner(context).drainAgentEvents();
}

fn controlMcpInstallationRequest(context: *anyopaque) ?control_ports.McpInstallIngress {
    return controlOwner(context).pendingMcpInstallation();
}
fn controlMcpStartInstallation(context: *anyopaque, id: u64, existing: ?[]const u8) control_ports.McpManagementError!mcp_configuration.CreateResult {
    return controlOwner(context).startMcpInstallation(id, existing);
}
fn controlMcpObserveInstallation(context: *anyopaque, id: ?[]const u8) ?control_ports.McpInstallObservation {
    return controlOwner(context).observeMcpInstallation(id);
}
fn controlMcpNextInstallationRetryCandidate(context: *anyopaque, task_id: u64, index: *usize) control_ports.McpManagementError!?product_mcp.InstallationRetryCandidate {
    const self = controlOwner(context);
    const runtime = if (self.mcp) |*value| value else return null;
    return runtime.nextInstallationRetryCandidate(task_id, index);
}
fn controlMcpUpdateInstallation(context: *anyopaque, generation: u64, input: mcp_configuration.InstallationUpdate) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).updateMcpInstallation(generation, input);
}
fn controlMcpCaptureInstallation(context: *anyopaque, generation: u64, id: []const u8, name: []const u8, manual: bool, secret: []u8) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).captureMcpInstallationCredential(generation, id, name, manual, secret);
}
fn controlMcpReplaceInstallation(context: *anyopaque, generation: u64, id: []const u8, revision: u64, connection: mcp_configuration.InstallationConnection) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).replaceMcpInstallation(generation, id, revision, connection);
}
fn controlMcpFinishInstallation(context: *anyopaque, id: []const u8, revision: u64, elapsed: u32) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).finishMcpInstallation(id, revision, elapsed);
}
fn controlMcpCancelInstallation(context: *anyopaque, id: []const u8, revision: u64) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).cancelMcpInstallation(id, revision);
}
fn controlMcpReleaseInstallation(context: *anyopaque, id: u64) void {
    const owner = controlOwner(context);
    const runtime = if (owner.mcp) |*value| value else return;
    if (runtime.releaseInstallation(owner.io, id)) owner.publishMcpRuntimeChanges();
}

fn controlMcpInspect(context: *anyopaque) ?mcp_configuration.ManagementInspection {
    return controlOwner(context).inspectMcpDesiredConfiguration();
}
fn controlMcpWriteDesired(context: *anyopaque, generation: u64, output: []u8) control_ports.McpManagementError![]const u8 {
    return controlOwner(context).writeMcpDesiredConfiguration(generation, output);
}
fn controlMcpBeginConnectionTest(context: *anyopaque, server_id: []const u8) control_ports.McpManagementError!void {
    return controlOwner(context).beginMcpConnectionTest(server_id);
}
fn controlMcpCompleteConnectionTest(context: *anyopaque, server_id: []const u8, outcome: McpConnectionTestOutcome, tools: u32, issues: u32) void {
    controlOwner(context).completeMcpConnectionTest(server_id, outcome, tools, issues);
}
fn controlMcpBeginApply(context: *anyopaque, generation: u64) control_ports.McpManagementError!void {
    return controlOwner(context).beginMcpConfigurationApply(generation);
}
fn controlMcpPrepareApply(context: *anyopaque, generation: u64, intent: mcp_configuration.RuntimeApplyIntent) control_ports.McpManagementError!?mcp_configuration.RuntimeApplyStep {
    return controlOwner(context).prepareMcpConfigurationStep(generation, intent);
}
fn controlMcpObserveProcess(context: *anyopaque, observation: mcp_configuration.ProcessObservation) control_ports.McpManagementError!bool {
    return controlOwner(context).observeMcpProcess(observation);
}
fn controlMcpObserveConnectionLoss(context: *anyopaque, server_id: []const u8, source: [32]u8) control_ports.McpManagementError!bool {
    return controlOwner(context).observeMcpConnectionLoss(server_id, source);
}
fn controlMcpCompleteApply(context: *anyopaque, generation: u64, preparation: *mcp_configuration.Preparation, manifest: *mcp_configuration.RuntimeManifest, activation: ?*lifecycle.McpActivation, selection: ?*lifecycle.McpSelection, activation_failed: bool) bool {
    return controlOwner(context).completeMcpConfigurationApply(generation, preparation, manifest, activation, selection, activation_failed);
}
fn controlMcpFailApply(context: *anyopaque, generation: u64, reason: mcp_configuration.RuntimeApplyFailure) void {
    controlOwner(context).failMcpConfigurationApply(generation, reason);
}
fn controlMcpAuthorizationOperation(context: *anyopaque) ?McpAuthorizationOperationView {
    return controlOwner(context).mcpAuthorizationOperation();
}
fn controlMcpBeginAuthorization(context: *anyopaque, generation: u64, server_id: []const u8) control_ports.McpManagementError!?McpAuthorizationStart {
    return controlOwner(context).beginMcpAuthorization(generation, server_id);
}
fn controlMcpAdvanceAuthorization(context: *anyopaque, operation_id: []const u8, phase: McpAuthorizationPhase) bool {
    return controlOwner(context).advanceMcpAuthorization(operation_id, phase);
}
fn controlMcpFinishAuthorization(context: *anyopaque, operation_id: []const u8, failure: ?McpAuthorizationFailure) bool {
    return controlOwner(context).finishMcpAuthorization(operation_id, failure);
}
fn controlMcpWriteApproval(context: *anyopaque, generation: u64, server_id: []const u8, output: []u8) control_ports.McpManagementError![]const u8 {
    return controlOwner(context).writeMcpConnectionApprovalDetails(generation, server_id, output);
}
fn controlMcpApproveConnection(context: *anyopaque, generation: u64, input: mcp_configuration.ApproveConnectionInput) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).approveMcpConnection(generation, input);
}
fn controlMcpValidateSecretCapture(context: *anyopaque, generation: u64, server_id: []const u8, target: McpSecretCaptureTarget) control_ports.McpManagementError!void {
    return controlOwner(context).validateMcpSecretCapture(generation, server_id, target);
}
fn controlMcpCaptureStaticSecret(context: *anyopaque, generation: u64, input: mcp_configuration.CaptureStaticSecretInput) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).captureMcpStaticSecret(generation, input);
}
fn controlMcpCaptureOauthClientSecret(context: *anyopaque, generation: u64, input: mcp_configuration.CaptureOauthClientSecretInput) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).captureMcpOauthClientSecret(generation, input);
}
fn controlMcpCaptureOauthResource(context: *anyopaque, generation: u64, input: mcp_configuration.CaptureOauthResourceInput) control_ports.McpManagementError!mcp_configuration.CaptureOauthResourceResult {
    return controlOwner(context).captureMcpOauthResource(generation, input);
}
fn controlMcpBeginDynamicRegistration(context: *anyopaque, input: mcp_configuration.OauthConsentInput) control_ports.McpManagementError!McpOauthOperationBeginOutcome {
    return controlOwner(context).beginMcpOauthDynamicRegistration(input);
}
fn controlMcpCompleteDynamicRegistration(context: *anyopaque, input: mcp_configuration.CompleteDynamicRegistrationInput) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).completeMcpOauthDynamicRegistration(input);
}
fn controlMcpBeginCodeExchange(context: *anyopaque, server_id: []const u8) control_ports.McpManagementError!McpOauthCodeExchangeBeginOutcome {
    return controlOwner(context).beginMcpOauthCodeExchange(server_id);
}
fn controlMcpCompleteCodeExchange(context: *anyopaque, input: mcp_configuration.CompleteCodeExchangeInput) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).completeMcpOauthCodeExchange(input);
}
fn controlMcpAuthorizeOauth(context: *anyopaque, plan: McpOauthAuthorizationPlan) control_ports.McpManagementError!McpOauthAuthorizationOutcome {
    return controlOwner(context).authorizeMcpOauth(plan);
}
fn controlMcpClearOauthOperation(context: *anyopaque, operation_id: []const u8) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).clearMcpOauthOperation(operation_id);
}
fn controlMcpRecoverOauthOperation(context: *anyopaque, operation_id: []const u8) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).recoverMcpOauthOperation(operation_id);
}

fn controlMcpNextOauthExpiry(context: *anyopaque) ?McpOauthExpiry {
    return controlOwner(context).nextMcpOauthExpiry();
}
fn controlMcpBeginOauthRefresh(context: *anyopaque, server_id: []const u8) control_ports.McpManagementError!McpOauthRefreshBeginOutcome {
    return controlOwner(context).beginMcpOauthRefresh(server_id);
}
fn controlMcpCompleteOauthRefresh(context: *anyopaque, input: mcp_configuration.CompleteRefreshInput, commit: McpOauthRuntimeCommit) control_ports.McpManagementError!mcp_configuration.ManagementOutcome {
    return controlOwner(context).completeMcpOauthRefresh(input, commit);
}
fn controlMcpRequireReauthorization(context: *anyopaque, failure: McpRuntimeAuthorizationFailure) control_ports.McpManagementError!McpRuntimeAuthorizationFailureOutcome {
    return controlOwner(context).requireMcpOauthReauthorization(failure);
}

fn controlSetScheduleBackgroundAvailable(context: *anyopaque, available: bool) void {
    controlOwner(context).setScheduleBackgroundAvailableNoFail(available);
}
