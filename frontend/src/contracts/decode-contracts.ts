import type {
  ConversationOutputView,
  LeftMediaCounts,
  OutputView,
  ProjectPinResult,
  SearchCursor,
  TaskPinnedResult,
  TaskProjectResult,
} from "./contracts.ts";
import {
  skillMutationReasons,
  skillImportEffects,
  skillImportPhases,
  fileActionStates,
  fileOpenKinds,
  outputKinds,
  audioMediaTypes,
  documentFormats,
  maxPreviewDocumentBytes,
  maxPreviewPlaybackBytes,
  maxPreviewImageBytes,
  maxDerivedSourceSide,
  maxFittedImageSide,
  maxFittedImagePixels,
  maxReducedImageBytes,
  maxReducedImageSide,
  runExcerptMaxBytes,
  type MediaThumbnailResponse,
  type PreviewSourceSize,
  modelErrorCategories,
  runGuidances,
  runProviderReasons,
  executionLosses,
  executionAvailabilities,
  executionRefusals,
  recoveryBlockers,
  type ExecutionStatus,
  type RunRecovery,
  runEnvironmentFaultKinds,
  type RunEnvironmentFault,
  accountAttemptActions,
  accountAttemptOutcomes,
  taskActionBlockers,
  sharedBusyReasons,
  sharedNotices,
  sharedProducts,
  sharedSegmentKinds,
  sharedSegmentStates,
  sharedRefusals,
  newTasksNotSharedReasons,
  sharedFolderStates,
  sharedRootProblems,
  sharedStates,
  sharedTakeovers,
  sharedChangeRefusals,
  sharedChanges,
  taskNavigationSignals,
  type RunModelError,
} from "./contracts.ts";
import {
  decodeTaskApprovalResultWire,
  decodeInboxViewWire,
  decodeInboxConversationPageWire,
  decodeInboxTaskDetailWire,
  decodeInboxFileOpenWire,
  decodeInboxSendResultWire,
  decodeInboxPeopleWire,
} from "./generated-wire.ts";
import {
  decodeScheduledTasksPermissionPresentation,
  decodeSeparateTaskPermissionPresentation,
  decodeScheduledTasksToolPresentation,
} from "./scheduled-tasks-tool.ts";
import { decodeKnowledgeToolPresentation } from "./knowledge-tool.ts";
import { decodeMemoryToolPresentation, type RunMemory } from "./memory-tool.ts";
import { optionalMessageQuotes } from "./message-quotes.ts";
import { TaskDetailContractError } from "./contract-error.ts";
import {
  WireDecodeError,
  exactKeys,
  fail,
  record,
  object,
  stringValue,
  booleanValue,
  arrayValue,
  wireId,
  u64WireInteger,
  positiveWireId,
  positiveU64WireId,
  numberValue,
  positiveNumber,
  nonNegativeNumber,
  enumValue,
} from "./wire-codec.ts";
import {
  viewBlockNames,
  sameViewScope,
  type ViewVersions,
  compactPhases,
} from "./contracts.ts";
import {
  sendInputReasons,
  modelInputBlockers,
  insertBlockers,
  insertNotices,
  withdrawInputReasons,
  stopInputReasons,
  goalStates,
  deleteInputReasons,
  executionRestartOutcomes,
  type DeleteInputResult,
  type ExecutionRestartOutcome,
  type SendInputResult,
  type InputSubmission,
  type WaitingInputView,
  type SentInputView,
  type TaskGoalView,
  type WaitingInputQueue,
  type InsertInputResult,
  type InterruptInputResult,
  type WithdrawInputResult,
  type StopInputResult,
  type TurnStartAnswerResult,
  type TurnStartView,
  type AdditionalInputView,
} from "./contracts.ts";
import {
  compactCauses,
  builtinProviderIds,
  permissionProfiles,
  approvalModes,
  taskApprovalModeReasons,
  type TaskApprovalModeResult,
  type TaskApprovalChange,
  type TaskApprovalResult,
  runCauses,
  type AccountCommandResult,
  type BuiltinProviderId,
  type ExecutionCommandResult,
  type ProviderCreateResult,
  type AccountView,
  type ModelsView,
  type CatalogModelView,
  reasoningEfforts,
  type ReasoningEffort,
  type ReasoningEffortChoice,
  type ReasoningEffortResult,
  type VipLock,
  type NewTaskAdmissionView,
  type ModelMetadata,
  type ModelMetadataProvenance,
  type CustomProviderCredentialStatus,
  type Protocol,
  type CustomProviderState,
  type CustomModelTestStatus,
  type HostSignal,
  type PendingUi,
  type PermissionHistory,
  type PermissionChoice,
  type PermissionOnceOnly,
  type CatalogRefreshResult,
  type CompactView,
  type RunInputView,
  type RunInputSkillView,
  type RunActivity,
  type RunView,
  type RunToolLog,
  type RunProcess,
  type ProcessStep,
  type ProcessToolKind,
  type ThinkingView,
  processToolKinds,
  type RunFileReferences,
  type RunProcessPage,
  type InstructionUse,
  type RunInstructions,
  type GlobalInstructionsView,
  type GlobalInstructionsSaveResult,
  type RunManifest,
  type SharedMessage,
  type SharedMessagePart,
  type SharedMessagesPage,
  type SharedSegment,
  type SharedSegments,
  type TaskSharing,
  type TaskSharingRow,
  type SharedCopyView,
  type TaskSummary,
  type ViewScope,
  type AttachmentChooseResult,
  type AttachmentAddResult,
  type AttachmentAddAcceptance,
  type AttachmentAddBeginResult,
  type AttachmentCancelResult,
  type AttachmentReceiveResult,
  type ScheduledTaskView,
  type PersistenceRecoveryOutcome,
  type SkillCatalogView,
  type SkillManagementView,
  type SkillManagementSummary,
  type SkillReadScope,
  type SkillReader,
  type SkillScopeView,
  type SkillEnablementResult,
  skillSourceCheckStates,
  skillSourceCheckReasons,
  skillOriginEcosystems,
  skillOriginScopes,
  type SkillSourceDiscovery,
  type McpManagementView,
  type McpMutationResult,
  type McpCreateResult,
  type McpConnector,
  type McpInstallation,
  mcpInstallationPhases,
  mcpInstallationFailures,
  type OfficeAnswerResult,
  type OfficeComponentView,
  type OfficeRequestView,
  officeComponentActions,
  officeComponentFailures,
  officeComponentPhases,
  type McpAuthorizationResult,
  type McpAuthorizationCancelResult,
  type McpRefreshResult,
  type McpConfigurationApplyResult,
  type McpConnectionTestResult,
  type McpHttpDraftProbeResult,
  type McpHttpDraftAddResult,
  mcpAvailabilities,
  mcpManagementHealthValues,
  mcpConfigurationApplyValues,
  mcpApplyStatusValues,
  mcpRuntimeAlignmentValues,
  mcpRuntimeStatusValues,
  mcpConnectionRecoveryValues,
  mcpDiagnosticValues,
  mcpNewTaskAccessValues,
  mcpAuthorizationStatusValues,
  mcpAuthorizationPhaseValues,
  mcpAuthorizationFailureSteps,
  mcpAuthorizationFailureReasons,
  type McpAuthorizationFailure,
  type SkillImportPreview,
  type SkillImportScope,
  type SkillImportOperation,
  type SkillMutationResult,
  type SkillExportResult,
  type SkillDetailResult,
  type SkillCatalogRefreshResult,
  type TaskView,
  type TaskMcpAuthority,
  type TaskCreateResult,
  type TaskCompactResult,
  type TaskRestoreResult,
  type TaskRunResult,
  type TaskModelSelectionResult,
  type TaskReasoningEffortResult,
  type ToolView,
  type FileReferenceView,
  type RunFileLink,
  type FileDescriptionResult,
  type DocumentMediaType,
  type FilePreviewResponse,
  type FileChangeDiffResult,
  type FileChangesPage,
  type FileChangeView,
  type UiRecord,
  type AppSnapshot,
  type AutomaticWorkspaceRootMutationResult,
  type WorkspaceChoice,
  type WorkspaceOpenResult,
  type WorkspaceView,
  workspaceOpenFailureReasons,
} from "./contracts.ts";
type JsonObject = Record<string, unknown>;
export function decodeFileActionResult(value: unknown) {
  const item = object(value, "$", ["generation", "operationId", "state"]);
  return {
    generation: positiveU64WireId(item.generation, "$.generation"),
    operationId: positiveU64WireId(item.operationId, "$.operationId"),
    state: enumValue(item.state, "$.state", fileActionStates),
  };
}
export function decodeFileActionCancel(value: unknown) {
  const item = object(value, "$", ["generation", "operationId", "cancelled"]);
  return {
    generation: positiveU64WireId(item.generation, "$.generation"),
    operationId: positiveU64WireId(item.operationId, "$.operationId"),
    cancelled: booleanValue(item.cancelled, "$.cancelled"),
  };
}
export function decodeExternalLinkOpenResult(value: unknown) {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "opened",
      "rejected",
      "unavailable",
    ] as const),
  };
}
export function decodeWorkspaceOpenResult(value: unknown): WorkspaceOpenResult {
  if (booleanValue(record(value, "$").opened, "$.opened")) {
    object(value, "$", ["opened"]);
    return { opened: true };
  }
  const item = object(value, "$", ["opened", "reason"]);
  return {
    opened: false,
    reason: enumValue(item.reason, "$.reason", workspaceOpenFailureReasons),
  };
}
const taskLifecycles = ["open", "closing"] as const;
const runPhases = [
  "queued",
  "running",
  "waiting_ui",
  "stopping",
  "completed",
  "stopped",
  "cancelled",
  "interrupted",
  "failed",
] as const;
const nonTerminalRunPhases = [
  "queued",
  "running",
  "waiting_ui",
  "stopping",
] as const;
const nonTerminalCompactPhases = ["queued", "compacting", "stopping"] as const;
const runOutcomes = [
  "completed",
  "stopped",
  "cancelled",
  "interrupted",
  "failed",
  "dependency_contract_failure",
] as const;
const simpleRunActivities = [
  "queued",
  "starting",
  "waiting_model",
  "thinking",
  "writing_response",
  "waiting_user",
  "compacting_context",
  "finalizing",
  "stopping",
] as const;
const uiRecordKinds = ["permission"] as const;
const uiRecordStates = [
  "allowed_once",
  "allowed_always",
  "denied",
  "denied_session",
  "cancelled",
  "unanswered",
  "skipped_for_input",
] as const;
const permissionDecisionSources = [
  "core_safety",
  "active_skill",
  "explicit_deny",
  "session_deny",
  "explicit_ask",
  "explicit_allow",
  "session_allow",
  "builtin_classification",
  "mode_fallback",
  "callback",
] as const;
const permissionCallbackOutcomes = [
  "answered",
  "user_cancelled",
  "unavailable",
  "contract_failure",
] as const;
const permissionChoices = [
  "deny_once",
  "allow_once",
  "allow_session",
] as const satisfies readonly PermissionChoice[];
const permissionOnceOnly = [
  "reviewer_denied",
  "hidden_content",
  "runs_code",
] as const satisfies readonly PermissionOnceOnly[];
const permissionInteractions = ["interactive", "noninteractive"] as const;
const maxCommentarySegmentsPerRun = 256;
const accountStates = [
  "checking",
  "signed_out",
  "authorizing",
  "authenticated",
] as const;
const accountSummaryOperations = ["idle", "refreshing"] as const;
const accountSummaryAvailabilities = [
  "unavailable",
  "loading",
  "ready",
  "stale",
] as const;
const accountUsageEligibilities = ["unknown", "disabled", "enabled"] as const;
const modelsCatalogStates = [
  "needs_authentication",
  "loading",
  "ready",
  "failed",
  "unavailable",
] as const;
const accountErrorCodes = [
  "none",
  "invalid_state",
  "operation_in_progress",
  "oauth_bind_failed",
  "oauth_browser_open_failed",
  "oauth_callback_rejected",
  "oauth_exchange_failed",
  "user_cancelled",
  "deadline_exceeded",
  "token_refresh_failed",
  "metask_unauthorized",
  "metask_token_invalid",
  "metask_rate_limited",
  "metask_service_unavailable",
  "metask_protocol_invalid",
  "metask_platform_unsupported",
  "credential_store_read_failed",
  "credential_store_write_failed",
  "credential_store_delete_failed",
  "credential_store_read_locked",
  "credential_store_write_locked",
  "credential_store_delete_locked",
  "credential_store_read_denied",
  "credential_store_write_denied",
  "credential_store_delete_denied",
  "generation_mismatch",
  "recovery_state_invalid",
  "refresh_schedule_failed",
  "local_resource_exhausted",
  "account_operation_failed",
] as const;
const modelsErrorCodes = [
  "none",
  "authorization_unavailable",
  "persistence_unavailable",
  "catalog_unavailable",
  "account_suspended",
  "catalog_invalid",
  "catalog_too_large",
  "no_models",
  "operation_in_progress",
  "local_resource_exhausted",
] as const;
const executionCommandErrorCodes = [
  "none",
  "operation_in_progress",
  "user_cancelled",
  "generation_mismatch",
  "no_models",
  "local_resource_exhausted",
  "credential_store_write_failed",
  "custom_provider_invalid",
  "custom_provider_not_found",
  "custom_provider_capture_unavailable",
  "custom_provider_persistence_unavailable",
  "custom_model_test_unavailable",
] as const;
const rendererBridgeConnectErrors = [
  "identity_mismatch",
  "revision_mismatch",
] as const;
const protocols = [
  "openai_responses",
  "anthropic_messages",
  "openai_chat_completions",
  "gemini_native",
] as const;
const newTaskAdmissionReasons = [
  "none",
  "shutting_down",
  "workspace_unavailable",
] as const;
const newTaskMetaskAdmissions = ["none", "recovering", "unreachable"] as const;
const customProviderProtocols = [
  "openai_responses",
  "anthropic_messages",
  "openai_chat_completions",
  "gemini_native",
] as const;
const customProviderStates = ["configuring", "ready", "disabled"] as const;
const customModelTestStatuses = [
  "untested",
  "testing",
  "connected",
  "failed",
] as const;
const modelMetadataProvenances = [
  "unknown",
  "user_declared",
  "provider_declared",
  "runtime_verified",
] as const;
const customProviderCredentialStatuses = [
  "missing",
  "ready",
  "invalid",
  "capture_unavailable",
] as const;
const workspaceAuthorizations = [
  "available",
  "removing",
  "reauthorization_required",
  "checking",
] as const;
const workspaceKinds = ["manual", "automatic"] as const;
const bindingAvailabilities = ["available", "unavailable"] as const;
const skillCatalogAvailabilities = [
  "uninitialized",
  "loading",
  "ready",
  "degraded",
  "unavailable",
] as const;
const skillCatalogIssueCodes = [
  "invalid_definition",
  "source_conflict",
  "invalid_resource",
  "invalid_invocation_name",
] as const;
const scheduledTaskHealth = [
  "ready",
  "paused",
  "needs_attention",
  "completed",
] as const;
const scheduledTaskFailureReasons = [
  "previous_task_running",
  "execution_changed",
  "workspace_unavailable",
  "capacity_reached",
  "shutting_down",
  "task_start_failed",
  "timer_unavailable",
  "persistence_failed",
  "host_interrupted",
  "permission_required",
] as const;
const scheduledTaskAdmissions = [
  "runnable",
  "waiting",
  "signed_out",
  "other_account",
  "model_unavailable",
  "source_changed",
] as const;
const taskCreateReasons = [
  "handoff_changed",
  "history_unavailable",
  "project_unavailable",
  "execution_unavailable",
  "schedule_persistence_unavailable",
  "schedule_persistence_failed",
  "schedule_persistence_outcome_unknown",
  "workspace_changed",
  "workspace_unavailable",
  "workspace_removing",
  "catalog_loading",
  "catalog_unavailable",
  "model_selection_changed",
  "stale_catalog",
  "capacity_reached",
  "session_releasing",
  "session_capacity",
  "session_close_failed",
  "shutting_down",
] as const;
const taskRunReasons = [
  "binding_changed",
  "binding_unavailable",
  "task_unavailable",
  "task_busy",
  "workspace_unavailable",
  "workspace_changed",
  "workspace_removing",
  "catalog_loading",
  "catalog_unavailable",
  "stale_catalog",
  "skill_not_found",
  "skill_unavailable",
  "invalid_skill_arguments",
  "missing_instruction",
  "unsupported_attachment",
  "mcp_update_failed",
  "capacity_reached",
  "shutting_down",
] as const;
const taskModelSelectionReasons = [
  "persistence_unavailable",
  "persistence_failed",
  "persistence_outcome_unknown",
  "model_changed",
  "model_selection_changed",
  "task_unavailable",
  "task_busy",
  "history_busy",
  "history_unconfirmed",
  "approval_mode_changing",
  "shutting_down",
  "capacity_reached",
] as const;
const taskCompactReasons = [
  "binding_changed",
  "binding_unavailable",
  "task_unavailable",
  "task_busy",
  "no_history",
  "capacity_reached",
  "shutting_down",
] as const;
const taskRestoreReasons = [
  "binding_changed",
  "task_unavailable",
  "recovery_unavailable",
  "capacity_reached",
  "session_releasing",
  "session_capacity",
  "session_close_failed",
  "shutting_down",
] as const;
const catalogRefreshReasons = [
  "workspace_changed",
  "binding_changed",
  "workspace_unavailable",
  "workspace_removing",
  "task_unavailable",
  "task_busy",
  "catalog_loading",
  "catalog_unavailable",
  "capacity_reached",
  "shutting_down",
] as const;
function nonEmptyString(value: unknown, path: string) {
  const result = stringValue(value, path);
  if (result.length === 0) fail(path, "expected non-empty string");
  return result;
}
function decimalString(value: unknown, path: string, signed = false) {
  const result = stringValue(value, path);
  const unsignedPattern = /^(0|[1-9][0-9]*)(?:\.[0-9]*[1-9])?$/;
  const signedPattern = /^-?(0|[1-9][0-9]*)(?:\.[0-9]*[1-9])?$/;
  if (
    !(signed ? signedPattern : unsignedPattern).test(result) ||
    result === "-0"
  )
    fail(path, "expected canonical decimal string");
  return result;
}
function nullableDecimalString(value: unknown, path: string, signed = false) {
  return value === null ? null : decimalString(value, path, signed);
}
function nullableWireId(value: unknown, path: string) {
  return value === null ? null : wireId(value, path);
}
function calendarDate(value: unknown, path: string) {
  const result = stringValue(value, path);
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(result);
  if (match === null) fail(path, "expected YYYY-MM-DD calendar date");
  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  const monthDays = [
    31,
    leap ? 29 : 28,
    31,
    30,
    31,
    30,
    31,
    31,
    30,
    31,
    30,
    31,
  ];
  if (
    year === 0 ||
    month < 1 ||
    month > 12 ||
    day < 1 ||
    day > monthDays[month - 1]!
  )
    fail(path, "expected valid calendar date");
  return result;
}
function nullableCalendarDate(value: unknown, path: string) {
  return value === null ? null : calendarDate(value, path);
}
function calendarDayNumber(value: string) {
  return Math.floor(Date.parse(`${value}T00:00:00Z`) / 86400000);
}
function nonNegativeFiniteNumber(value: unknown, path: string) {
  if (typeof value !== "number" || !Number.isFinite(value) || value < 0)
    fail(path, "expected non-negative finite number");
  return value;
}
function nullableObject<T>(
  value: unknown,
  path: string,
  decode: (item: unknown, path: string) => T,
): T | null {
  return value === null ? null : decode(value, path);
}
function nullableEnum<const T extends readonly string[]>(
  value: unknown,
  path: string,
  values: T,
): T[number] | null {
  return value === null ? null : enumValue(value, path, values);
}
/** A goal's round is never told before its Run. */
function decodeSentInput(value: unknown, path: string): SentInputView {
  const input = decodeRunInput(value, path);
  return input.kind === "goal" ? fail(path, "unexpected goal round") : input;
}
function decodeRunInput(value: unknown, path: string): RunInputView {
  if (typeof value !== "object" || value === null || Array.isArray(value))
    fail(path, "expected object");
  const kind = enumValue((value as JsonObject).kind, `${path}.kind`, [
    "text",
    "skill",
    "multimodal",
    "retry",
    "goal",
  ] as const);
  if (kind === "retry" || kind === "goal") {
    object(value, path, ["kind"]);
    return { kind };
  }
  const quotes = optionalMessageQuotes(value, path);
  if (kind === "text") {
    const item = object(value, path, [
      "kind",
      "text",
      ...quotes.key,
      "redacted",
    ]);
    return {
      kind,
      text: stringValue(item.text, `${path}.text`),
      ...quotes.field,
      redacted: booleanValue(item.redacted, `${path}.redacted`),
    };
  }
  if (kind === "multimodal") {
    const item = object(value, path, [
      "kind",
      "text",
      "attachments",
      "skill",
      ...quotes.key,
      "redacted",
    ]);
    const attachments = arrayValue(
      item.attachments,
      `${path}.attachments`,
      (attachmentValue, attachmentPath) => {
        const candidate = attachmentValue as JsonObject;
        const attachmentKind = enumValue(
          candidate?.kind,
          `${attachmentPath}.kind`,
          ["image", "file"] as const,
        );
        const flags = (["canReference", "referenced"] as const).filter((key) =>
          Object.hasOwn(candidate, key),
        );
        const attachment = object(
          attachmentValue,
          attachmentPath,
          attachmentKind === "image"
            ? [
                "kind",
                "format",
                "displayName",
                "sizeBytes",
                "media",
                ...flags,
                "redacted",
              ]
            : ["kind", "displayName", "sizeBytes", "redacted", ...flags],
        );
        for (const key of flags)
          if (candidate[key] !== true)
            fail(attachmentPath, `expected true for ${key}`);
        const common = {
          ...(candidate.referenced === true
            ? { referenced: true as const }
            : {}),
          ...(candidate.canReference === true
            ? { canReference: true as const }
            : {}),
          displayName: nonEmptyString(
            attachment.displayName,
            `${attachmentPath}.displayName`,
          ),
          sizeBytes: positiveWireId(
            attachment.sizeBytes,
            `${attachmentPath}.sizeBytes`,
          ),
          redacted: booleanValue(
            attachment.redacted,
            `${attachmentPath}.redacted`,
          ),
        };
        return attachmentKind === "image"
          ? {
              kind: attachmentKind,
              format: enumValue(attachment.format, `${attachmentPath}.format`, [
                "png",
                "jpeg",
                "webp",
              ] as const),
              media: booleanValue(attachment.media, `${attachmentPath}.media`),
              ...common,
            }
          : { kind: attachmentKind, ...common };
      },
    );
    if (attachments.length === 0)
      fail(`${path}.attachments`, "multimodal input requires attachments");
    let skill: RunInputSkillView | null = null;
    if (item.skill !== null) {
      const selected = object(item.skill, `${path}.skill`, [
        "skillId",
        "catalogRevision",
        "invocationName",
        "displayName",
      ]);
      skill = {
        skillId: nonEmptyString(selected.skillId, `${path}.skill.skillId`),
        catalogRevision: nonEmptyString(
          selected.catalogRevision,
          `${path}.skill.catalogRevision`,
        ),
        invocationName: nonEmptyString(
          selected.invocationName,
          `${path}.skill.invocationName`,
        ),
        displayName: nonEmptyString(
          selected.displayName,
          `${path}.skill.displayName`,
        ),
      };
    }
    return {
      kind,
      text: item.text === null ? null : stringValue(item.text, `${path}.text`),
      attachments,
      skill,
      ...quotes.field,
      redacted: booleanValue(item.redacted, `${path}.redacted`),
    };
  }
  const item = object(value, path, [
    "kind",
    "skillId",
    "catalogRevision",
    "invocationName",
    "displayName",
    "argumentValues",
    ...quotes.key,
    "redacted",
  ]);
  return {
    kind,
    skillId: nonEmptyString(item.skillId, `${path}.skillId`),
    catalogRevision: nonEmptyString(
      item.catalogRevision,
      `${path}.catalogRevision`,
    ),
    invocationName: nonEmptyString(
      item.invocationName,
      `${path}.invocationName`,
    ),
    displayName: nonEmptyString(item.displayName, `${path}.displayName`),
    argumentValues: arrayValue(
      item.argumentValues,
      `${path}.argumentValues`,
      stringValue,
    ),
    ...quotes.field,
    redacted: booleanValue(item.redacted, `${path}.redacted`),
  };
}
function decodeSkillCatalog(value: unknown, path: string): SkillCatalogView {
  const item = object(value, path, [
    "availability",
    "redacted",
    "revision",
    "selectionRevision",
    "skills",
    "issues",
  ]);
  const availability = enumValue(
    item.availability,
    `${path}.availability`,
    skillCatalogAvailabilities,
  );
  const revision =
    item.revision === null
      ? null
      : nonEmptyString(item.revision, `${path}.revision`);
  const selectionRevision =
    item.selectionRevision === null
      ? null
      : positiveWireId(item.selectionRevision, `${path}.selectionRevision`);
  const skills = arrayValue(
    item.skills,
    `${path}.skills`,
    (value, itemPath) => {
      const skill = object(value, itemPath, [
        "skillId",
        "skillPolicyKey",
        "invocationName",
        "displayName",
        "description",
        "argumentNames",
        "maxValues",
        "enabled",
      ]);
      const argumentNames = arrayValue(
        skill.argumentNames,
        `${itemPath}.argumentNames`,
        nonEmptyString,
      );
      const maxValues = nonNegativeNumber(
        skill.maxValues,
        `${itemPath}.maxValues`,
      );
      if (argumentNames.length > maxValues)
        fail(itemPath, "argument names exceed max values");
      return {
        skillId: nonEmptyString(skill.skillId, `${itemPath}.skillId`),
        skillPolicyKey: nonEmptyString(
          skill.skillPolicyKey,
          `${itemPath}.skillPolicyKey`,
        ),
        invocationName: nonEmptyString(
          skill.invocationName,
          `${itemPath}.invocationName`,
        ),
        displayName: nonEmptyString(
          skill.displayName,
          `${itemPath}.displayName`,
        ),
        description: stringValue(skill.description, `${itemPath}.description`),
        argumentNames,
        maxValues,
        enabled: booleanValue(skill.enabled, `${itemPath}.enabled`),
      };
    },
  );
  const issues = arrayValue(
    item.issues,
    `${path}.issues`,
    (value, itemPath) => {
      const issue = object(value, itemPath, ["code", "invocationName"]);
      return {
        code: enumValue(issue.code, `${itemPath}.code`, skillCatalogIssueCodes),
        invocationName:
          issue.invocationName === null
            ? null
            : nonEmptyString(
                issue.invocationName,
                `${itemPath}.invocationName`,
              ),
      };
    },
  );
  const available = availability === "ready" || availability === "degraded";
  if (available !== (revision !== null))
    fail(path, "availability and revision must agree");
  if (available !== (selectionRevision !== null))
    fail(path, "availability and selection revision must agree");
  if (!available && (skills.length !== 0 || issues.length !== 0))
    fail(path, "an unavailable catalog cannot expose descriptors");
  if (
    (availability === "ready" && issues.length !== 0) ||
    (availability === "degraded" && issues.length === 0)
  )
    fail(path, "catalog health and issues must agree");
  const skillIds = new Set(skills.map((skill) => skill.skillId));
  const policyKeys = new Set(skills.map((skill) => skill.skillPolicyKey));
  const invocationNames = new Set(skills.map((skill) => skill.invocationName));
  if (
    skillIds.size !== skills.length ||
    policyKeys.size !== skills.length ||
    invocationNames.size !== skills.length
  )
    fail(path, "catalog skill identities must be unique");
  return {
    availability,
    redacted: booleanValue(item.redacted, `${path}.redacted`),
    revision,
    selectionRevision,
    skills,
    issues,
  };
}
const skillSummaryFields = [
  "availability",
  "enablementAvailability",
  "importOperation",
];
function skillSummary(
  item: Record<string, unknown>,
  path: string,
): SkillManagementSummary {
  const availability = enumValue(item.availability, `${path}.availability`, [
    "unavailable",
    "ready",
    "read_failed",
    "corrupt",
    "write_failed",
    "outcome_unknown",
  ] as const);
  const enablementAvailability = enumValue(
    item.enablementAvailability,
    `${path}.enablementAvailability`,
    [
      "unavailable",
      "ready",
      "read_failed",
      "corrupt",
      "write_failed",
      "outcome_unknown",
    ] as const,
  );
  return {
    availability,
    enablementAvailability,
    importOperation:
      item.importOperation === null
        ? null
        : decodeSkillImportOperation(
            item.importOperation,
            path + ".importOperation",
          ),
  };
}
function decodeSkillManagementSummary(value: unknown, path: string) {
  return skillSummary(object(value, path, skillSummaryFields), path);
}
function decodeSkillManagement(
  value: unknown,
  path: string,
): SkillManagementView {
  const item = object(value, path, [...skillSummaryFields, "assets"]);
  const summary = skillSummary(item, path);
  const { availability } = summary;
  const assets = arrayValue(
    item.assets,
    `${path}.assets`,
    (value, itemPath) => {
      const asset = object(value, itemPath, [
        "installId",
        "sourceKind",
        "origin",
        "scope",
        "managementState",
        "skillId",
        "skillPolicyKey",
        "invocationName",
        "displayName",
        "description",
        "argumentNames",
        "maxValues",
        "canExport",
        "canReimport",
        "canUninstall",
        "canRetry",
        "enabled",
        "enablementState",
        "canSetEnabled",
        "selectionRevision",
        "issueCodes",
      ]);
      const scopeValue = object(asset.scope, `${itemPath}.scope`, [
        "kind",
        "workspaceId",
      ]);
      const scopeKind = enumValue(scopeValue.kind, `${itemPath}.scope.kind`, [
        "personal",
        "project",
        "external",
      ] as const);
      const scope =
        scopeKind === "project"
          ? {
              kind: scopeKind,
              workspaceId: positiveWireId(
                scopeValue.workspaceId,
                `${itemPath}.scope.workspaceId`,
              ),
            }
          : { kind: scopeKind, workspaceId: null };
      if (scopeKind !== "project" && scopeValue.workspaceId !== null)
        fail(`${itemPath}.scope`, "non-project scope cannot name a workspace");
      return {
        installId:
          asset.installId === null
            ? null
            : nonEmptyString(asset.installId, `${itemPath}.installId`),
        sourceKind: enumValue(asset.sourceKind, `${itemPath}.sourceKind`, [
          "local_package",
          "local_directory",
          "builtin",
          "external",
        ] as const),
        origin: decodeSkillOrigin(asset.origin, `${itemPath}.origin`),
        scope,
        managementState: enumValue(
          asset.managementState,
          `${itemPath}.managementState`,
          [
            "ready",
            "pending_verification",
            "recovery_required",
            "externally_managed",
          ] as const,
        ),
        skillId:
          asset.skillId === null
            ? null
            : nonEmptyString(asset.skillId, `${itemPath}.skillId`),
        skillPolicyKey:
          asset.skillPolicyKey === null
            ? null
            : nonEmptyString(
                asset.skillPolicyKey,
                `${itemPath}.skillPolicyKey`,
              ),
        invocationName: nonEmptyString(
          asset.invocationName,
          `${itemPath}.invocationName`,
        ),
        displayName: nonEmptyString(
          asset.displayName,
          `${itemPath}.displayName`,
        ),
        description: stringValue(asset.description, `${itemPath}.description`),
        argumentNames: arrayValue(
          asset.argumentNames,
          `${itemPath}.argumentNames`,
          nonEmptyString,
        ),
        maxValues: nonNegativeNumber(asset.maxValues, `${itemPath}.maxValues`),
        canExport: booleanValue(asset.canExport, `${itemPath}.canExport`),
        canReimport: booleanValue(asset.canReimport, `${itemPath}.canReimport`),
        canUninstall: booleanValue(
          asset.canUninstall,
          `${itemPath}.canUninstall`,
        ),
        canRetry: booleanValue(asset.canRetry, `${itemPath}.canRetry`),
        enabled:
          asset.enabled === null
            ? null
            : booleanValue(asset.enabled, `${itemPath}.enabled`),
        enablementState:
          asset.enablementState === null
            ? null
            : enumValue(asset.enablementState, `${itemPath}.enablementState`, [
                "inherit",
                "enabled",
                "disabled",
              ] as const),
        canSetEnabled: booleanValue(
          asset.canSetEnabled,
          `${itemPath}.canSetEnabled`,
        ),
        selectionRevision:
          asset.selectionRevision === null
            ? null
            : positiveWireId(
                asset.selectionRevision,
                `${itemPath}.selectionRevision`,
              ),
        issueCodes: arrayValue(
          asset.issueCodes,
          `${itemPath}.issueCodes`,
          (value, issuePath) =>
            enumValue(value, issuePath, skillCatalogIssueCodes),
        ),
      };
    },
  );
  for (const asset of assets) {
    if (
      asset.sourceKind === "builtin" &&
      (asset.installId !== null ||
        asset.managementState !== "externally_managed" ||
        asset.canExport ||
        asset.canReimport ||
        asset.canUninstall ||
        asset.canRetry)
    )
      fail(path, "built-in skills cannot expose file management");
    if (
      asset.canUninstall &&
      asset.installId === null &&
      (availability !== "ready" ||
        asset.sourceKind !== "external" ||
        asset.scope.kind !== "personal" ||
        asset.managementState !== "externally_managed" ||
        asset.origin?.ecosystem !== "agents" ||
        asset.origin.scope !== "personal" ||
        !asset.skillId)
    )
      fail(path, "external uninstall requires a personal .agents Skill");
    if (
      asset.managementState === "recovery_required" &&
      (asset.installId === null ||
        asset.canExport ||
        asset.canReimport ||
        asset.canUninstall)
    )
      fail(
        path,
        "recovery requires a managed asset without ordinary file actions",
      );
    if (
      asset.canRetry &&
      (availability !== "ready" ||
        asset.installId === null ||
        !["recovery_required", "pending_verification"].includes(
          asset.managementState,
        ))
    )
      fail(path, "retry requires trusted management and a recoverable asset");
    const enablementFields = [
      asset.enabled,
      asset.enablementState,
      asset.selectionRevision,
    ];
    const hasAnyEnablement = enablementFields.some((value) => value !== null);
    const hasEnablement = enablementFields.every((value) => value !== null);
    if (hasAnyEnablement !== hasEnablement)
      fail(path, "enablement state and revision must be published together");
    if (asset.canSetEnabled !== hasEnablement)
      fail(path, "settable assets require enablement state and revision");
    if (asset.scope.kind === "personal" && asset.enablementState === "inherit")
      fail(path, "personal assets cannot inherit enablement");
  }
  return { ...summary, assets };
}
export function decodeSkillScope(
  value: unknown,
  scope: SkillReadScope,
  reader: SkillReader,
): SkillScopeView {
  const item = object(value, "$", [
    "available",
    "catalog",
    "sourceDiscovery",
    "management",
  ]);
  if (!booleanValue(item.available, "$.available")) {
    for (const field of ["catalog", "sourceDiscovery", "management"] as const)
      if (item[field] !== null)
        fail(`$.${field}`, "an unavailable scope carries no view");
    return {
      available: false,
      catalog: null,
      sourceDiscovery: null,
      management: null,
    };
  }
  const management =
    reader === "management"
      ? decodeSkillManagement(item.management, "$.management")
      : null;
  if (!management && item.management !== null)
    fail("$.management", "unexpected management inventory");
  if (
    management?.assets.some(
      (asset) =>
        asset.scope.kind !== scope.kind ||
        (scope.kind === "project" &&
          asset.scope.workspaceId !== scope.workspaceId),
    )
  )
    fail("$.management.assets", "asset belongs to another scope");
  return {
    available: true,
    catalog: decodeSkillCatalog(item.catalog, "$.catalog"),
    sourceDiscovery: decodeSkillSourceDiscovery(
      item.sourceDiscovery,
      "$.sourceDiscovery",
      scope.kind,
    ),
    management,
  };
}
function decodeSkillOrigin(
  value: unknown,
  path: string,
): SkillManagementView["assets"][number]["origin"] {
  if (value === null) return null;
  const item = object(value, path, ["ecosystem", "scope"]);
  return {
    ecosystem: enumValue(
      item.ecosystem,
      `${path}.ecosystem`,
      skillOriginEcosystems,
    ),
    scope: enumValue(item.scope, `${path}.scope`, skillOriginScopes),
  };
}
function decodeSkillSourceDiscovery(
  value: unknown,
  path: string,
  context: "personal" | "project",
): SkillSourceDiscovery {
  if (value === null) return null;
  const expected =
    context === "personal"
      ? (["agents.user.default"] as const)
      : (["agents.user.default", "agents.workspace.default"] as const);
  const checks = arrayValue(value, path, (value, checkPath) => {
    const check = object(value, checkPath, ["sourceId", "state", "reason"]);
    const sourceId = enumValue(
      check.sourceId,
      `${checkPath}.sourceId`,
      expected,
    );
    const state = enumValue(
      check.state,
      `${checkPath}.state`,
      skillSourceCheckStates,
    );
    const reason =
      check.reason === null
        ? null
        : enumValue(
            check.reason,
            `${checkPath}.reason`,
            skillSourceCheckReasons,
          );
    if ((state === "error") !== (reason !== null))
      fail(checkPath, "root check state and reason disagree");
    return { sourceId, state, reason };
  });
  if (
    checks.length !== expected.length ||
    new Set(checks.map((check) => check.sourceId)).size !== expected.length
  )
    fail(path, "expected the complete scoped root checks");
  return checks;
}
function nullableBoolean(value: unknown, path: string): boolean | null {
  return value === null ? null : booleanValue(value, path);
}
function modelTokenLimit(value: unknown, path: string): string | null {
  if (value === null) return null;
  const result = positiveWireId(value, path);
  if (
    result.length > 20 ||
    (result.length === 20 && result > "18446744073709551615")
  )
    fail(path, "expected positive u64 token limit");
  return result;
}
function decodeModelMetadata(value: unknown, path: string): ModelMetadata {
  const item = object(value, path, [
    "maxInputTokens",
    "maxOutputTokens",
    "capabilities",
  ]);
  const capsPath = `${path}.capabilities`;
  const caps = object(item.capabilities, capsPath, [
    "textInput",
    "audioInput",
    "videoInput",
    "output",
    "imageInput",
    "pdfInput",
    "batch",
    "citations",
    "codeExecution",
    "structuredOutputs",
    "thinking",
    "effort",
    "contextManagement",
  ]);
  const output = object(caps.output, `${capsPath}.output`, [
    "text",
    "image",
    "audio",
    "video",
    "embedding",
  ]);
  const thinking = object(caps.thinking, `${capsPath}.thinking`, [
    "supported",
    "adaptive",
    "enabled",
  ]);
  const effort = object(caps.effort, `${capsPath}.effort`, [
    "supported",
    "low",
    "medium",
    "high",
    "max",
  ]);
  const contextManagement = object(
    caps.contextManagement,
    `${capsPath}.contextManagement`,
    [
      "supported",
      "clearThinking20251015",
      "clearToolUses20250919",
      "compact20260112",
    ],
  );
  return {
    maxInputTokens: modelTokenLimit(
      item.maxInputTokens,
      `${path}.maxInputTokens`,
    ),
    maxOutputTokens: modelTokenLimit(
      item.maxOutputTokens,
      `${path}.maxOutputTokens`,
    ),
    capabilities: {
      textInput: nullableBoolean(caps.textInput, `${capsPath}.textInput`),
      audioInput: nullableBoolean(caps.audioInput, `${capsPath}.audioInput`),
      videoInput: nullableBoolean(caps.videoInput, `${capsPath}.videoInput`),
      output: {
        text: nullableBoolean(output.text, `${capsPath}.output.text`),
        image: nullableBoolean(output.image, `${capsPath}.output.image`),
        audio: nullableBoolean(output.audio, `${capsPath}.output.audio`),
        video: nullableBoolean(output.video, `${capsPath}.output.video`),
        embedding: nullableBoolean(
          output.embedding,
          `${capsPath}.output.embedding`,
        ),
      },
      imageInput: nullableBoolean(caps.imageInput, `${capsPath}.imageInput`),
      pdfInput: nullableBoolean(caps.pdfInput, `${capsPath}.pdfInput`),
      batch: nullableBoolean(caps.batch, `${capsPath}.batch`),
      citations: nullableBoolean(caps.citations, `${capsPath}.citations`),
      codeExecution: nullableBoolean(
        caps.codeExecution,
        `${capsPath}.codeExecution`,
      ),
      structuredOutputs: nullableBoolean(
        caps.structuredOutputs,
        `${capsPath}.structuredOutputs`,
      ),
      thinking: {
        supported: nullableBoolean(
          thinking.supported,
          `${capsPath}.thinking.supported`,
        ),
        adaptive: nullableBoolean(
          thinking.adaptive,
          `${capsPath}.thinking.adaptive`,
        ),
        enabled: nullableBoolean(
          thinking.enabled,
          `${capsPath}.thinking.enabled`,
        ),
      },
      effort: {
        supported: nullableBoolean(
          effort.supported,
          `${capsPath}.effort.supported`,
        ),
        low: nullableBoolean(effort.low, `${capsPath}.effort.low`),
        medium: nullableBoolean(effort.medium, `${capsPath}.effort.medium`),
        high: nullableBoolean(effort.high, `${capsPath}.effort.high`),
        max: nullableBoolean(effort.max, `${capsPath}.effort.max`),
      },
      contextManagement: {
        supported: nullableBoolean(
          contextManagement.supported,
          `${capsPath}.contextManagement.supported`,
        ),
        clearThinking20251015: nullableBoolean(
          contextManagement.clearThinking20251015,
          `${capsPath}.contextManagement.clearThinking20251015`,
        ),
        clearToolUses20250919: nullableBoolean(
          contextManagement.clearToolUses20250919,
          `${capsPath}.contextManagement.clearToolUses20250919`,
        ),
        compact20260112: nullableBoolean(
          contextManagement.compact20260112,
          `${capsPath}.contextManagement.compact20260112`,
        ),
      },
    },
  };
}
function decodeAccountAttempt(value: unknown, path: string) {
  if (value === null) return null;
  const item = object(value, path, [
    "id",
    "action",
    "outcome",
    "errorCode",
    "safeDiagnostic",
  ]);
  const outcome =
    item.outcome === null
      ? null
      : enumValue(item.outcome, `${path}.outcome`, accountAttemptOutcomes);
  const errorCode = enumValue(
    item.errorCode,
    `${path}.errorCode`,
    accountErrorCodes,
  );
  const safeDiagnostic = stringValue(
    item.safeDiagnostic,
    `${path}.safeDiagnostic`,
  );
  if (errorCode === "none" && safeDiagnostic.length !== 0)
    fail(path, "safe diagnostic requires an Account error");
  if (outcome === null && errorCode !== "none")
    fail(path, "an attempt underway has no result yet");
  if (
    outcome === "failed" &&
    (errorCode === "none" || errorCode === "user_cancelled")
  )
    fail(path, "a failed attempt names its failure");
  if (outcome === "succeeded" && errorCode !== "none")
    fail(path, "a successful attempt has no error");
  return {
    id: positiveU64WireId(item.id, `${path}.id`),
    action: enumValue(item.action, `${path}.action`, accountAttemptActions),
    outcome,
    errorCode,
    safeDiagnostic,
  };
}
/** A VIP level as the Host takes one: two digits at most. */
function vipLevelValue(value: unknown, path: string, min: 0 | 1) {
  const level = numberValue(value, path);
  if (level < min || level > 99) fail(path, "expected VIP level");
  return level;
}
function decodeAccount(value: unknown, path: string): AccountView {
  const item = object(value, path, [
    "state",
    "actions",
    "unreachable",
    "attempt",
    "accountId",
    "displayName",
    "emailHint",
    "phoneHint",
    "errorCode",
    "safeDiagnostic",
    "summary",
    "avatarRevision",
  ]);
  const state = enumValue(item.state, `${path}.state`, accountStates);
  const actionsPath = `${path}.actions`;
  const actionItem = object(item.actions, actionsPath, [
    "cancel",
    "retry",
    "login",
    "logout",
    "clear",
  ]);
  const actions = {
    cancel: booleanValue(actionItem.cancel, `${actionsPath}.cancel`),
    retry: booleanValue(actionItem.retry, `${actionsPath}.retry`),
    login: booleanValue(actionItem.login, `${actionsPath}.login`),
    logout: booleanValue(actionItem.logout, `${actionsPath}.logout`),
    clear: booleanValue(actionItem.clear, `${actionsPath}.clear`),
  };
  const unreachable = booleanValue(item.unreachable, `${path}.unreachable`);
  const attempt = decodeAccountAttempt(item.attempt, `${path}.attempt`);
  const accountId = stringValue(item.accountId, `${path}.accountId`);
  const displayName = stringValue(item.displayName, `${path}.displayName`);
  const emailHint = stringValue(item.emailHint, `${path}.emailHint`);
  const phoneHint = stringValue(item.phoneHint, `${path}.phoneHint`);
  const errorCode = enumValue(
    item.errorCode,
    `${path}.errorCode`,
    accountErrorCodes,
  );
  const safeDiagnostic = stringValue(
    item.safeDiagnostic,
    `${path}.safeDiagnostic`,
  );
  const summaryPath = `${path}.summary`;
  const summaryItem = object(item.summary, summaryPath, [
    "operation",
    "usageEligibility",
    "history",
    "vipLevel",
  ]);
  const operation = enumValue(
    summaryItem.operation,
    `${summaryPath}.operation`,
    accountSummaryOperations,
  );
  const usageEligibility = enumValue(
    summaryItem.usageEligibility,
    `${summaryPath}.usageEligibility`,
    accountUsageEligibilities,
  );
  const historyPath = `${summaryPath}.history`;
  const historyItem = object(summaryItem.history, historyPath, [
    "availability",
    "startDate",
    "endDate",
    "days",
    "syncedAt",
    "errorCode",
    "safeDiagnostic",
  ]);
  const history = {
    availability: enumValue(
      historyItem.availability,
      `${historyPath}.availability`,
      accountSummaryAvailabilities,
    ),
    startDate: nullableCalendarDate(
      historyItem.startDate,
      `${historyPath}.startDate`,
    ),
    endDate: nullableCalendarDate(
      historyItem.endDate,
      `${historyPath}.endDate`,
    ),
    days: arrayValue(
      historyItem.days,
      `${historyPath}.days`,
      (value, dayPath) => {
        const day = object(value, dayPath, [
          "date",
          "inputTokens",
          "outputTokens",
          "cacheCreationTokens",
          "cacheReadTokens",
          "totalTokens",
          "actualCostU",
        ]);
        return {
          date: calendarDate(day.date, `${dayPath}.date`),
          inputTokens: decimalString(day.inputTokens, `${dayPath}.inputTokens`),
          outputTokens: decimalString(
            day.outputTokens,
            `${dayPath}.outputTokens`,
          ),
          cacheCreationTokens: decimalString(
            day.cacheCreationTokens,
            `${dayPath}.cacheCreationTokens`,
          ),
          cacheReadTokens: decimalString(
            day.cacheReadTokens,
            `${dayPath}.cacheReadTokens`,
          ),
          totalTokens: decimalString(day.totalTokens, `${dayPath}.totalTokens`),
          actualCostU: decimalString(day.actualCostU, `${dayPath}.actualCostU`),
        };
      },
    ),
    syncedAt: nullableWireId(historyItem.syncedAt, `${historyPath}.syncedAt`),
    errorCode: enumValue(
      historyItem.errorCode,
      `${historyPath}.errorCode`,
      accountErrorCodes,
    ),
    safeDiagnostic: stringValue(
      historyItem.safeDiagnostic,
      `${historyPath}.safeDiagnostic`,
    ),
  };
  if (history.days.length > 371) fail(historyPath, "too many history days");
  if (history.startDate !== null && history.endDate !== null) {
    if (history.startDate > history.endDate)
      fail(historyPath, "history range must be ordered");
    const startDay = calendarDayNumber(history.startDate);
    const rangeDays = calendarDayNumber(history.endDate) - startDay + 1;
    if ((startDay + 3) % 7 !== 0 || rangeDays < 365 || rangeDays > 371)
      fail(historyPath, "history range must align 53 week columns from Monday");
    let previousDate: string | null = null;
    for (const [index, day] of history.days.entries()) {
      if (day.date < history.startDate || day.date > history.endDate)
        fail(
          `${historyPath}.days[${index}]`,
          "history date is outside the range",
        );
      if (previousDate !== null && previousDate >= day.date)
        fail(
          `${historyPath}.days[${index}]`,
          "history dates must be strictly ordered",
        );
      previousDate = day.date;
    }
  }
  if (
    state !== "authenticated" &&
    (accountId.length !== 0 ||
      displayName.length !== 0 ||
      emailHint.length !== 0 ||
      phoneHint.length !== 0)
  )
    fail(path, "a non-authenticated Account must hide identity");
  if (state === "authenticated" && accountId.length === 0)
    fail(path, "an authenticated Account requires identity");
  if (actions.retry && (errorCode === "none" || state === "authorizing"))
    fail(path, "only a failure may be retried");
  if (actions.cancel && state !== "authorizing")
    fail(path, "cancellation requires active authorization");
  if (actions.login && state !== "signed_out" && state !== "checking")
    fail(path, "only a login that is not verified may sign in again");
  if (actions.logout && state === "signed_out")
    fail(path, "a signed-out Account cannot sign out");
  if (actions.clear && state !== "signed_out")
    fail(path, "only a signed-out Account clears what was left");
  if (unreachable && state !== "checking" && state !== "authenticated")
    fail(path, "only a held or verified login waits to reach Metask");
  if (errorCode === "none" && safeDiagnostic.length !== 0)
    fail(path, "safe diagnostic requires an Account error");
  if (history.errorCode === "none" && history.safeDiagnostic.length !== 0)
    fail(historyPath, "safe diagnostic requires an Account error");
  const historyCarriesData =
    history.availability === "ready" || history.availability === "stale";
  if (historyCarriesData) {
    if (
      history.startDate === null ||
      history.endDate === null ||
      history.syncedAt === null
    )
      fail(historyPath, "summary data must match availability");
  } else if (
    history.startDate !== null ||
    history.endDate !== null ||
    history.days.length !== 0 ||
    history.syncedAt !== null
  ) {
    fail(historyPath, "summary data must match availability");
  }
  if (
    usageEligibility === "disabled" &&
    (history.availability !== "unavailable" || history.errorCode !== "none")
  )
    fail(historyPath, "disabled usage must remain unavailable");
  const vipLevel =
    summaryItem.vipLevel === null
      ? null
      : vipLevelValue(summaryItem.vipLevel, `${summaryPath}.vipLevel`, 0);
  if (
    state !== "authenticated" &&
    (operation !== "idle" ||
      usageEligibility !== "unknown" ||
      history.availability !== "unavailable" ||
      history.errorCode !== "none" ||
      vipLevel !== null)
  )
    fail(summaryPath, "a non-authenticated Account must hide its summary");
  const avatarRevision =
    item.avatarRevision === null
      ? null
      : positiveU64WireId(item.avatarRevision, `${path}.avatarRevision`);
  if (state !== "authenticated" && avatarRevision !== null)
    fail(path, "only a signed-in Account has a picture");
  return {
    state,
    actions,
    unreachable,
    attempt,
    accountId,
    displayName,
    emailHint,
    phoneHint,
    errorCode,
    safeDiagnostic,
    summary: { operation, usageEligibility, history, vipLevel },
    avatarRevision,
  };
}
function decodeModelRef(value: unknown, path: string) {
  if (value === null) return null;
  const item = object(value, path, ["sourceId", "modelId"]);
  const result = {
    sourceId: stringValue(item.sourceId, `${path}.sourceId`),
    modelId: stringValue(item.modelId, `${path}.modelId`),
  };
  if (result.sourceId.length === 0 || result.modelId.length === 0)
    fail(path, "a model reference requires source and model identities");
  return result;
}
function decodeRequiredModelRef(value: unknown, path: string) {
  const result = decodeModelRef(value, path);
  if (result === null) fail(path, "expected model reference");
  return result;
}
function decodeCustomProviders(value: unknown, path: string) {
  const customProviders = arrayValue(value, path, (value, itemPath) => {
    const provider = object(value, itemPath, [
      "id",
      "builtinProviderId",
      "displayName",
      "protocol",
      "normalizedBaseUrl",
      "state",
      "credentialStatus",
      "enabled",
      "providerRevision",
      "sourceGeneration",
      "catalogGeneration",
      "models",
    ]);
    const models = arrayValue(
      provider.models,
      `${itemPath}.models`,
      (modelValue, modelPath) => {
        const model = object(modelValue, modelPath, [
          "id",
          "displayName",
          "metadata",
          "metadataProvenance",
          "testStatus",
          "ready",
        ]);
        return {
          id: stringValue(model.id, `${modelPath}.id`),
          displayName: stringValue(
            model.displayName,
            `${modelPath}.displayName`,
          ),
          metadata: decodeModelMetadata(
            model.metadata,
            `${modelPath}.metadata`,
          ),
          metadataProvenance: enumValue(
            model.metadataProvenance,
            `${modelPath}.metadataProvenance`,
            modelMetadataProvenances,
          ) as ModelMetadataProvenance,
          testStatus: enumValue(
            model.testStatus,
            `${modelPath}.testStatus`,
            customModelTestStatuses,
          ) as CustomModelTestStatus,
          ready: booleanValue(model.ready, `${modelPath}.ready`),
        };
      },
    );
    return {
      id: stringValue(provider.id, `${itemPath}.id`),
      builtinProviderId:
        provider.builtinProviderId === null
          ? null
          : (enumValue(
              provider.builtinProviderId,
              `${itemPath}.builtinProviderId`,
              builtinProviderIds,
            ) as BuiltinProviderId),
      displayName: stringValue(provider.displayName, `${itemPath}.displayName`),
      protocol: enumValue(
        provider.protocol,
        `${itemPath}.protocol`,
        customProviderProtocols,
      ) as Protocol,
      normalizedBaseUrl: stringValue(
        provider.normalizedBaseUrl,
        `${itemPath}.normalizedBaseUrl`,
      ),
      state: enumValue(
        provider.state,
        `${itemPath}.state`,
        customProviderStates,
      ) as CustomProviderState,
      credentialStatus: enumValue(
        provider.credentialStatus,
        `${itemPath}.credentialStatus`,
        customProviderCredentialStatuses,
      ) as CustomProviderCredentialStatus,
      enabled: booleanValue(provider.enabled, `${itemPath}.enabled`),
      providerRevision: wireId(
        provider.providerRevision,
        `${itemPath}.providerRevision`,
      ),
      sourceGeneration: wireId(
        provider.sourceGeneration,
        `${itemPath}.sourceGeneration`,
      ),
      catalogGeneration: wireId(
        provider.catalogGeneration,
        `${itemPath}.catalogGeneration`,
      ),
      models,
    };
  });
  if (
    new Set(customProviders.map((provider) => provider.id)).size !==
    customProviders.length
  )
    fail(path, "provider identities must be unique");
  for (const [index, provider] of customProviders.entries()) {
    const providerPath = `${path}[${index}]`;
    if (
      new Set(provider.models.map((model) => model.id)).size !==
      provider.models.length
    )
      fail(`${providerPath}.models`, "model identities must be unique");
    if (
      provider.state === "ready" &&
      (provider.credentialStatus !== "ready" ||
        !provider.enabled ||
        !provider.models.some((model) => model.ready))
    )
      fail(providerPath, "a ready provider must be verified and usable");
    if (
      provider.state !== "ready" &&
      provider.models.some((model) => model.ready)
    )
      fail(providerPath, "only a ready provider can retain model readiness");
  }
  return customProviders;
}
function decodeReasoningEffortChoice(
  value: unknown,
  path: string,
): ReasoningEffortChoice {
  const choice = object(value, path, ["efforts", "selected"]);
  const efforts = arrayValue(
    choice.efforts,
    `${path}.efforts`,
    (effort, effortPath) =>
      enumValue(effort, effortPath, reasoningEfforts) as ReasoningEffort,
  );
  if (efforts.length < 2 || new Set(efforts).size !== efforts.length)
    fail(`${path}.efforts`, "expected two distinct efforts or more");
  const selected = enumValue(
    choice.selected,
    `${path}.selected`,
    reasoningEfforts,
  ) as ReasoningEffort;
  if (!efforts.includes(selected))
    fail(`${path}.selected`, "expected one of the offered efforts");
  return { efforts, selected };
}
function decodeVipLock(value: unknown, path: string): VipLock {
  const { minLevel } = object(value, path, ["minLevel"]);
  return {
    minLevel:
      minLevel === null ? null : vipLevelValue(minLevel, `${path}.minLevel`, 1),
  };
}
function decodeCatalogModels(value: unknown, path: string): CatalogModelView[] {
  const models = arrayValue(value, path, (value, modelPath) => {
    const model = object(value, modelPath, [
      "id",
      "displayName",
      "metadata",
      "metadataProvenance",
      "reasoningEffort",
      "vipLock",
    ]);
    return {
      id: stringValue(model.id, `${modelPath}.id`),
      displayName: stringValue(model.displayName, `${modelPath}.displayName`),
      metadata: decodeModelMetadata(model.metadata, `${modelPath}.metadata`),
      metadataProvenance: enumValue(
        model.metadataProvenance,
        `${modelPath}.metadataProvenance`,
        modelMetadataProvenances,
      ) as ModelMetadataProvenance,
      reasoningEffort: nullableObject(
        model.reasoningEffort,
        `${modelPath}.reasoningEffort`,
        decodeReasoningEffortChoice,
      ),
      vipLock: nullableObject(
        model.vipLock,
        `${modelPath}.vipLock`,
        decodeVipLock,
      ),
    };
  });
  if (new Set(models.map((model) => model.id)).size !== models.length)
    fail(path, "model identities must be unique");
  return models;
}
function decodeModels(value: unknown, path: string): ModelsView {
  const item = object(value, path, [
    "availability",
    "persistenceHealth",
    "providers",
    "defaultSelection",
    "defaultSelectionDisplayName",
    "selectionRevision",
    "operation",
    "errorCode",
    "builtinProviderPresets",
    "customProviders",
  ]);
  const builtinProviderPresets = arrayValue(
    item.builtinProviderPresets,
    `${path}.builtinProviderPresets`,
    (value, itemPath) => {
      const preset = object(value, itemPath, [
        "id",
        "displayName",
        "protocol",
        "defaultBaseUrl",
        "apiKeyUrl",
        "documentationUrl",
        "modelIds",
      ]);
      return {
        id: enumValue(
          preset.id,
          `${itemPath}.id`,
          builtinProviderIds,
        ) as BuiltinProviderId,
        displayName: stringValue(preset.displayName, `${itemPath}.displayName`),
        protocol: enumValue(
          preset.protocol,
          `${itemPath}.protocol`,
          customProviderProtocols,
        ) as Protocol,
        defaultBaseUrl: stringValue(
          preset.defaultBaseUrl,
          `${itemPath}.defaultBaseUrl`,
        ),
        apiKeyUrl: stringValue(preset.apiKeyUrl, `${itemPath}.apiKeyUrl`),
        documentationUrl: stringValue(
          preset.documentationUrl,
          `${itemPath}.documentationUrl`,
        ),
        modelIds: arrayValue(
          preset.modelIds,
          `${itemPath}.modelIds`,
          (value, modelPath) => {
            const id = stringValue(value, modelPath);
            if (!id || new TextEncoder().encode(id).length > 256)
              fail(modelPath, "expected a bounded model id");
            return id;
          },
        ),
      };
    },
  );
  if (
    new Set(builtinProviderPresets.map((preset) => preset.id)).size !==
    builtinProviderPresets.length
  )
    fail(`${path}.builtinProviderPresets`, "preset identities must be unique");
  const providers = arrayValue(
    item.providers,
    `${path}.providers`,
    (value, itemPath) => {
      const provider = object(value, itemPath, [
        "id",
        "displayName",
        "recommended",
        "catalogState",
        "principalRef",
        "models",
        "catalogGeneration",
        "sourceGeneration",
        "errorCode",
        "safeDiagnostic",
      ]);
      const models = decodeCatalogModels(provider.models, `${itemPath}.models`);
      return {
        id: stringValue(provider.id, `${itemPath}.id`),
        displayName: stringValue(
          provider.displayName,
          `${itemPath}.displayName`,
        ),
        recommended: booleanValue(
          provider.recommended,
          `${itemPath}.recommended`,
        ),
        catalogState: enumValue(
          provider.catalogState,
          `${itemPath}.catalogState`,
          modelsCatalogStates,
        ),
        principalRef: stringValue(
          provider.principalRef,
          `${itemPath}.principalRef`,
        ),
        models,
        catalogGeneration: wireId(
          provider.catalogGeneration,
          `${itemPath}.catalogGeneration`,
        ),
        sourceGeneration: wireId(
          provider.sourceGeneration,
          `${itemPath}.sourceGeneration`,
        ),
        errorCode: enumValue(
          provider.errorCode,
          `${itemPath}.errorCode`,
          modelsErrorCodes,
        ),
        safeDiagnostic: stringValue(
          provider.safeDiagnostic,
          `${itemPath}.safeDiagnostic`,
        ),
      };
    },
  );
  if (
    new Set(providers.map((provider) => provider.id)).size !== providers.length
  )
    fail(`${path}.providers`, "provider identities must be unique");
  const defaultSelection = decodeModelRef(
    item.defaultSelection,
    `${path}.defaultSelection`,
  );
  const defaultSelectionDisplayName =
    item.defaultSelectionDisplayName === null
      ? null
      : nonEmptyString(
          item.defaultSelectionDisplayName,
          `${path}.defaultSelectionDisplayName`,
        );
  if (
    defaultSelectionDisplayName !== null &&
    defaultSelection?.sourceId !== "metask"
  )
    fail(
      `${path}.defaultSelectionDisplayName`,
      "display name requires a Metask preference",
    );
  // Durable selections are intent. An authoritative ready catalog can
  // exclude them; Host admission and commands validate current membership.
  return {
    availability: enumValue(
      item.availability,
      `${path}.availability`,
      modelsCatalogStates,
    ),
    persistenceHealth: enumValue(
      item.persistenceHealth,
      `${path}.persistenceHealth`,
      ["ready", "read_failed", "outcome_unknown", "unavailable"] as const,
    ),
    providers,
    defaultSelection,
    defaultSelectionDisplayName,
    selectionRevision: wireId(
      item.selectionRevision,
      `${path}.selectionRevision`,
    ),
    operation: enumValue(item.operation, `${path}.operation`, [
      "idle",
      "refreshing_catalog",
    ] as const),
    errorCode: enumValue(item.errorCode, `${path}.errorCode`, modelsErrorCodes),
    builtinProviderPresets,
    customProviders: decodeCustomProviders(
      item.customProviders,
      `${path}.customProviders`,
    ),
  };
}
function decodeNewTaskAdmission(
  value: unknown,
  path: string,
): NewTaskAdmissionView {
  const item = object(value, path, ["available", "reason", "metask"]);
  const available = booleanValue(item.available, `${path}.available`);
  const reason = enumValue(
    item.reason,
    `${path}.reason`,
    newTaskAdmissionReasons,
  );
  if (available !== (reason === "none"))
    fail(path, "available admission must have no blocking reason");
  const metask = enumValue(
    item.metask,
    `${path}.metask`,
    newTaskMetaskAdmissions,
  );
  return { available, reason, metask };
}
function decodePresentationAnchor(value: unknown, path: string) {
  const item = object(value, path, ["afterOutputCount", "presentationOrder"]);
  const afterOutputCount = nonNegativeNumber(
    item.afterOutputCount,
    `${path}.afterOutputCount`,
  );
  if (afterOutputCount > 257) fail(path, "anchor exceeds output capacity");
  return {
    afterOutputCount,
    presentationOrder: positiveU64WireId(
      item.presentationOrder,
      `${path}.presentationOrder`,
    ),
  };
}
const fileReferenceFields = ["id", "title", "displayPath"];
function decodeFileReference(value: unknown, path: string): FileReferenceView {
  return fileReference(object(value, path, fileReferenceFields), path);
}
function fileReference(item: JsonObject, path: string): FileReferenceView {
  return {
    id: stringValue(item.id, `${path}.id`),
    title: stringValue(item.title, `${path}.title`),
    displayPath: stringValue(item.displayPath, `${path}.displayPath`),
  };
}
function decodeRunFileLink(value: unknown, path: string): RunFileLink {
  const item = object(value, path, [...fileReferenceFields, "path"]);
  return {
    ...fileReference(item, path),
    path: stringValue(item.path, `${path}.path`),
  };
}
export function decodeWorkspaceDirectory(
  value: unknown,
): import("./contracts.ts").WorkspaceDirectory {
  const item = object(value, "$", [
    "state",
    "entries",
    "truncated",
    "redacted",
  ]);
  const state = enumValue(item.state, "$.state", [
    "ready",
    "busy",
    "missing",
    "restricted",
    "error",
  ] as const);
  const entries = arrayValue(item.entries, "$.entries", (value, path) => {
    const entry = object(value, path, ["name", "kind"]);
    const name = nonEmptyString(entry.name, `${path}.name`);
    if (
      name === "." ||
      name === ".." ||
      /[\\/:\x00-\x1f\x7f\ud800-\udfff]/u.test(name) ||
      new TextEncoder().encode(name).length > 4096
    )
      fail(path, "invalid directory entry name");
    return {
      name,
      kind: enumValue(entry.kind, `${path}.kind`, [
        "file",
        "directory",
      ] as const),
    };
  });
  const truncated = booleanValue(item.truncated, "$.truncated");
  const redacted = booleanValue(item.redacted, "$.redacted");
  if (
    entries.length > 512 ||
    entries.reduce(
      (bytes, entry) => bytes + new TextEncoder().encode(entry.name).length,
      0,
    ) >
      64 * 1024 ||
    new Set(entries.map((entry) => entry.name)).size !== entries.length
  )
    fail("$.entries", "invalid directory entry set");
  if (state !== "ready" && (entries.length || truncated || redacted))
    fail("$", "non-ready directory contains content");
  return { state, entries, truncated, redacted };
}
export function decodeFileDescription(
  value: unknown,
): FileDescriptionResult | { state: "busy"; file: null } {
  const item = object(value, "$", ["state", "file"]);
  const state = enumValue(item.state, "$.state", [
    "ready",
    "busy",
    "missing",
    "restricted",
    "changing",
    "error",
  ] as const);
  if (state !== "ready") {
    if (item.file !== null) fail("$.file", "only a ready answer has a file");
    return { state, file: null };
  }
  const kind = enumValue(record(item.file, "$.file").kind, "$.file.kind", [
    "image",
    "video",
    "audio",
    "file",
  ] as const);
  const file = object(item.file, "$.file", [
    "kind",
    "sizeBytes",
    ...(kind === "image" ? ["width", "height"] : []),
    ...(kind === "file" ? ["previewable"] : []),
  ]);
  const sizeBytes = u64WireInteger(file.sizeBytes, "$.file.sizeBytes");
  if (kind === "image")
    return {
      state,
      file: {
        kind,
        sizeBytes,
        width: sourceSide(file.width, "$.file.width"),
        height: sourceSide(file.height, "$.file.height"),
      },
    };
  if (kind === "video" || kind === "audio")
    return { state, file: { kind, sizeBytes } };
  return {
    state,
    file: {
      kind,
      sizeBytes,
      previewable: booleanValue(file.previewable, "$.file.previewable"),
    },
  };
}
/// A page of what a Task's Runs changed. A Run that goes on from the page
/// before is named again, so each page is in order by itself.
export function decodeFileChangesPage(value: unknown): FileChangesPage {
  const item = object(value, "$", ["runs", "next"]);
  const runs = arrayValue(item.runs, "$.runs", (raw, path) => {
    const run = object(raw, path, ["runId", "changes"]);
    const changes = arrayValue(
      run.changes,
      `${path}.changes`,
      decodeFileChange,
    );
    if (
      changes.length === 0 ||
      changes.some(
        ({ order }, index) =>
          index > 0 && BigInt(order) <= BigInt(changes[index - 1]!.order),
      )
    )
      fail(`${path}.changes`, "a listed Run has changes, in order");
    return { runId: positiveWireId(run.runId, `${path}.runId`), changes };
  });
  if (
    runs.some(
      ({ runId }, index) =>
        index > 0 && BigInt(runId) <= BigInt(runs[index - 1]!.runId),
    )
  )
    fail("$.runs", "Runs are listed in order");
  if (item.next === null) return { runs, next: null };
  const next = object(item.next, "$.next", ["runId", "order"]);
  const last = runs.at(-1);
  if (
    !last ||
    next.runId !== last.runId ||
    next.order !== last.changes.at(-1)!.order
  )
    fail("$.next", "a page goes on from its last record");
  return {
    runs,
    next: { runId: last!.runId, order: last!.changes.at(-1)!.order },
  };
}
/// One side of an image the Host derives from: past this it is a file.
function sourceSide(value: unknown, path: string): number {
  if (
    typeof value !== "number" ||
    !Number.isInteger(value) ||
    value < 1 ||
    value > maxDerivedSourceSide
  )
    fail(path, "invalid image dimension");
  return value as number;
}
/** Where the Host serves what a preview hands over: under the origin its
 * WebView gives the interface's own assets, on either platform. */
const previewAddress =
  /^(?:https:\/\/native-sdk-app\.localhost|zero:\/\/app)\/preview\/[a-f0-9]{48}$/;

function handedOver(entry: Record<string, unknown>, path: string) {
  const address = stringValue(entry.address, `${path}.address`);
  const version = stringValue(entry.version, `${path}.version`);
  if (!previewAddress.test(address) || !/^[a-f0-9]{16}$/.test(version))
    fail(path, "invalid preview address");
  return { address, version };
}

export function decodeFilePreview(value: unknown): FilePreviewResponse {
  const raw = record(value, "$");
  const hasImage = Object.hasOwn(raw, "image");
  const hasVideo = Object.hasOwn(raw, "video");
  const hasAudio = Object.hasOwn(raw, "audio");
  const hasDocument = Object.hasOwn(raw, "document");
  const hasReason = Object.hasOwn(raw, "reason");
  if (
    [hasImage, hasVideo, hasAudio, hasDocument].filter(Boolean).length > 1 ||
    ((hasVideo || hasAudio || hasDocument) && hasReason)
  )
    fail("$", "unexpected preview media");
  const item = object(value, "$", [
    ...(hasImage ? ["image"] : []),
    ...(hasVideo ? ["video"] : []),
    ...(hasAudio ? ["audio"] : []),
    ...(hasDocument ? ["document"] : []),
    ...(hasReason ? ["reason"] : []),
    "state",
    "content",
    "truncated",
    "redacted",
  ]);
  const state = enumValue(item.state, "$.state", [
    "ready",
    "busy",
    "stale_security",
    "missing",
    "restricted",
    "unsupported",
    "changing",
    "error",
  ] as const);
  const reason = hasReason
    ? enumValue(item.reason, "$.reason", [
        "capacity",
        "image_limit",
        "animated_image",
        "document_limit",
      ] as const)
    : undefined;
  if (reason && state !== (reason === "capacity" ? "error" : "unsupported"))
    fail("$.reason", "reason does not go with this preview state");
  const content = stringValue(item.content, "$.content");
  const truncated = booleanValue(item.truncated, "$.truncated");
  const redacted = booleanValue(item.redacted, "$.redacted");
  function whole<MediaType extends string>(
    kind: "video" | "audio" | "document",
    mediaTypes: readonly MediaType[],
    minimumBytes: number,
    maximumBytes: number,
  ) {
    const path = `$.${kind}`;
    const entry = object(item[kind], path, [
      "address",
      "version",
      "mediaType",
      "sizeBytes",
      "securityEpoch",
    ]);
    const mediaType = enumValue(
      entry.mediaType,
      `${path}.mediaType`,
      mediaTypes,
    );
    const sizeBytes = Number(
      positiveU64WireId(entry.sizeBytes, `${path}.sizeBytes`),
    );
    const securityEpoch = positiveU64WireId(
      entry.securityEpoch,
      `${path}.securityEpoch`,
    );
    if (
      content !== "" ||
      truncated ||
      redacted ||
      sizeBytes < minimumBytes ||
      sizeBytes > maximumBytes
    )
      fail(path, `invalid ${kind} preview descriptor`);
    return {
      ...handedOver(entry, path),
      mediaType,
      sizeBytes,
      securityEpoch,
    };
  }
  const video = hasVideo
    ? whole("video", ["video/mp4"] as const, 16, maxPreviewPlaybackBytes)
    : undefined;
  const audio = hasAudio
    ? whole("audio", audioMediaTypes, 12, maxPreviewPlaybackBytes)
    : undefined;
  const document = hasDocument
    ? whole(
        "document",
        Object.keys(documentFormats) as DocumentMediaType[],
        4,
        maxPreviewDocumentBytes,
      )
    : undefined;
  let image: FilePreviewResponse["image"];
  if (hasImage) {
    const entry = object(item.image, "$.image", [
      "address",
      "version",
      "mediaType",
      "sizeBytes",
      "width",
      "height",
      "original",
      "securityEpoch",
    ]);
    const mediaType = enumValue(entry.mediaType, "$.image.mediaType", [
      "image/png",
      "image/jpeg",
      "image/webp",
    ] as const);
    const sizeBytes = Number(
      positiveU64WireId(entry.sizeBytes, "$.image.sizeBytes"),
    );
    const width = positiveNumber(entry.width, "$.image.width");
    const height = positiveNumber(entry.height, "$.image.height");
    const securityEpoch = positiveU64WireId(
      entry.securityEpoch,
      "$.image.securityEpoch",
    );
    let original: PreviewSourceSize | null = null;
    if (entry.original !== null) {
      const size = object(entry.original, "$.image.original", [
        "width",
        "height",
      ]);
      original = {
        width: sourceSide(size.width, "$.image.original.width"),
        height: sourceSide(size.height, "$.image.original.height"),
      };
    }
    // An original within the WebView limits, or the Host's fit of one past
    // them: re-encoded, so never WebP, and no larger than what it fits.
    const bounded = original
      ? mediaType !== "image/webp" &&
        Math.max(width, height) <= maxFittedImageSide &&
        width * height <= maxFittedImagePixels &&
        width <= Math.max(original.width, original.height) &&
        height <= Math.max(original.width, original.height)
      : width <= 8192 && height <= 8192 && width * height <= 16777216;
    if (
      state !== "ready" ||
      content !== "" ||
      truncated ||
      redacted ||
      sizeBytes > maxPreviewImageBytes ||
      !Number.isInteger(width) ||
      !Number.isInteger(height) ||
      !bounded
    )
      fail("$.image", "invalid bounded original-image descriptor");
    image = {
      ...handedOver(entry, "$.image"),
      mediaType,
      sizeBytes,
      width,
      height,
      original,
      securityEpoch,
    };
  }
  if (
    state !== "ready" &&
    (hasImage ||
      hasVideo ||
      hasAudio ||
      hasDocument ||
      content !== "" ||
      truncated ||
      redacted)
  )
    fail("$", "non-ready preview must not publish content or success facts");
  return {
    state,
    content,
    truncated,
    redacted,
    ...(image ? { image } : {}),
    ...(video ? { video } : {}),
    ...(audio ? { audio } : {}),
    ...(document ? { document } : {}),
    ...(reason ? { reason } : {}),
  };
}
export function decodeMediaThumbnail(value: unknown): MediaThumbnailResponse {
  const raw = record(value, "$");
  const state = enumValue(raw.state, "$.state", [
    "ready",
    "busy",
    "missing",
    "restricted",
    "unsupported",
    "changing",
    "error",
  ] as const);
  if (state === "unsupported" && Object.hasOwn(raw, "reason")) {
    object(value, "$", ["state", "reason"]);
    return {
      state,
      reason: enumValue(raw.reason, "$.reason", [
        "image_limit",
        "animated_image",
      ] as const),
    };
  }
  if (state !== "ready") {
    object(value, "$", ["state"]);
    return { state };
  }
  const item = object(value, "$", ["state", "thumbnail"]);
  const entry = object(item.thumbnail, "$.thumbnail", [
    "mediaType",
    "sizeBytes",
    "width",
    "height",
    "sourceWidth",
    "sourceHeight",
    "securityEpoch",
    "dataBase64",
  ]);
  // WebP is the account picture as Metask encodes it; derived pixels are PNG
  // or JPEG.
  const mediaType = enumValue(entry.mediaType, "$.thumbnail.mediaType", [
    "image/png",
    "image/jpeg",
    "image/webp",
  ] as const);
  const sizeBytes = Number(
    positiveU64WireId(entry.sizeBytes, "$.thumbnail.sizeBytes"),
  );
  const width = positiveNumber(entry.width, "$.thumbnail.width");
  const height = positiveNumber(entry.height, "$.thumbnail.height");
  // Both are known, or neither is: a chip's derivative does not record them.
  if ((entry.sourceWidth === null) !== (entry.sourceHeight === null))
    fail("$.thumbnail", "partial source size");
  const source =
    entry.sourceWidth === null
      ? null
      : {
          width: sourceSide(entry.sourceWidth, "$.thumbnail.sourceWidth"),
          height: sourceSide(entry.sourceHeight, "$.thumbnail.sourceHeight"),
        };
  const securityEpoch = positiveU64WireId(
    entry.securityEpoch,
    "$.thumbnail.securityEpoch",
  );
  const dataBase64 = stringValue(entry.dataBase64, "$.thumbnail.dataBase64");
  if (
    sizeBytes > maxReducedImageBytes ||
    !Number.isInteger(width) ||
    !Number.isInteger(height) ||
    Math.max(width, height) > maxReducedImageSide ||
    dataBase64.length !== Math.ceil(sizeBytes / 3) * 4 ||
    !/^[A-Za-z0-9+/]+={0,2}$/.test(dataBase64)
  )
    fail("$.thumbnail", "invalid derived thumbnail descriptor");
  return {
    state,
    thumbnail: {
      mediaType,
      sizeBytes,
      width,
      height,
      source,
      securityEpoch,
      dataBase64,
    },
  };
}
export function decodePreviewRelease(
  value: unknown,
  generation: string,
  previewId: string,
) {
  const item = object(value, "$", ["generation", "previewId", "released"]);
  if (
    item.generation !== generation ||
    item.previewId !== previewId ||
    item.released !== true
  )
    fail("$", "invalid preview release confirmation");
}
export function decodeFileChangeDiff(value: unknown): FileChangeDiffResult {
  const recordValue = record(value, "$fileChangeDiff");
  const status = enumValue(recordValue.status, "$fileChangeDiff.status", [
    "ready",
    "unavailable",
  ] as const);
  if (status === "ready") {
    const item = object(value, "$fileChangeDiff", [
      "status",
      "content",
      "complete",
      "redacted",
    ]);
    return {
      status,
      content: stringValue(item.content, "$fileChangeDiff.content"),
      complete: booleanValue(item.complete, "$fileChangeDiff.complete"),
      redacted: booleanValue(item.redacted, "$fileChangeDiff.redacted"),
    };
  }
  const item = object(value, "$fileChangeDiff", [
    "status",
    "reason",
    "content",
  ]);
  const content = stringValue(item.content, "$fileChangeDiff.content");
  if (content !== "")
    fail("$fileChangeDiff.content", "must be empty when unavailable");
  return {
    status,
    reason: enumValue(item.reason, "$fileChangeDiff.reason", [
      "not_recorded",
      "capacity",
      "missing",
      "corrupt",
    ] as const),
    content: "",
  };
}
function trueValue(value: unknown, path: string): true {
  if (value !== true) fail(path, "expected true");
  return true;
}
function decodeToolEntry(
  value: unknown,
  path: string,
  paged: boolean,
): ToolView {
  const transportTruncated =
    paged && Object.hasOwn(record(value, path), "transportTruncated");
  const item = object(value, path, [
    "afterOutputCount",
    ...(transportTruncated ? ["transportTruncated"] : []),
    "bash",
    "presentation",
    "errorDetail",
    "id",
    "order",
    "name",
    "mcpToolName",
    "connectorNamespace",
    "approvalRequestId",
    "input",
    "progress",
    "content",
    "state",
    "isError",
    "elapsedMs",
    "inputTruncated",
    "progressTruncated",
    "contentTruncated",
    "redacted",
    "fileRefs",
  ]);
  const state = enumValue(item.state, `${path}.state`, [
    "running",
    "completed",
    "failed",
  ] as const);
  const isError = booleanValue(item.isError, `${path}.isError`);
  if ((state === "failed") !== isError)
    fail(path, "tool failure state and error flag must agree");
  const bash = decodeBashPresentation(item.bash, `${path}.bash`);
  const presentation = decodeToolPresentation(
    item.presentation,
    `${path}.presentation`,
  );
  const errorDetail =
    item.errorDetail === null
      ? null
      : stringValue(item.errorDetail, `${path}.errorDetail`);
  if (bash !== null && item.name !== "Bash")
    fail(path, "Bash presentation requires Bash identity");
  if (
    presentation !== null &&
    presentation.kind !== toolPresentationKind(item.name)
  )
    fail(path, "tool presentation does not match tool identity");
  if (presentation !== null && item.inputTruncated === true)
    fail(path, "truncated tool input cannot expose a typed presentation");
  if (errorDetail !== null && state !== "failed")
    fail(path, "tool error detail requires a failed tool");
  if (
    presentation !== null &&
    (presentation.kind === "bash_output" ||
      presentation.kind === "web_fetch" ||
      presentation.kind === "scheduled_tasks" ||
      presentation.kind === "memory" ||
      presentation.kind === "knowledge") &&
    presentation.result !== null &&
    (state === "running" || item.contentTruncated === true)
  )
    fail(path, "unfinished or truncated tools cannot expose a typed result");
  if (bash?.result && (state === "running" || item.contentTruncated === true))
    fail(path, "unfinished or truncated tools cannot expose a Bash result");
  if (bash !== null && bash.command !== null && item.inputTruncated === true)
    fail(path, "truncated tool input cannot expose a Bash command");
  return {
    afterOutputCount:
      item.afterOutputCount === null
        ? null
        : processAnchor(item.afterOutputCount, path),
    bash,
    presentation,
    errorDetail,
    id: stringValue(item.id, `${path}.id`),
    order: positiveWireId(item.order, `${path}.order`),
    name: stringValue(item.name, `${path}.name`),
    mcpToolName:
      item.mcpToolName === null
        ? null
        : nonEmptyString(item.mcpToolName, `${path}.mcpToolName`),
    connectorNamespace:
      item.connectorNamespace === null
        ? null
        : nonEmptyString(item.connectorNamespace, `${path}.connectorNamespace`),
    approvalRequestId: nullableWireId(
      item.approvalRequestId,
      `${path}.approvalRequestId`,
    ),
    input: stringValue(item.input, `${path}.input`),
    progress: stringValue(item.progress, `${path}.progress`),
    content: stringValue(item.content, `${path}.content`),
    state,
    isError,
    elapsedMs: wireId(item.elapsedMs, `${path}.elapsedMs`),
    inputTruncated: booleanValue(item.inputTruncated, `${path}.inputTruncated`),
    progressTruncated: booleanValue(
      item.progressTruncated,
      `${path}.progressTruncated`,
    ),
    contentTruncated: booleanValue(
      item.contentTruncated,
      `${path}.contentTruncated`,
    ),
    redacted: booleanValue(item.redacted, `${path}.redacted`),
    ...(transportTruncated
      ? {
          transportTruncated: trueValue(
            item.transportTruncated,
            `${path}.transportTruncated`,
          ),
        }
      : {}),
    fileRefs: arrayValue(
      item.fileRefs,
      `${path}.fileRefs`,
      decodeFileReference,
    ),
  };
}
function toolPresentationKind(name: unknown) {
  switch (name) {
    case "Read":
      return "read";
    case "Write":
      return "write";
    case "Edit":
      return "edit";
    case "Glob":
      return "glob";
    case "Grep":
      return "grep";
    case "BashOutput":
      return "bash_output";
    case "KillShell":
      return "kill_shell";
    case "WebSearch":
      return "web_search";
    case "WebFetch":
      return "web_fetch";
    case "Skill":
      return "skill";
    case "ManageScheduledTasks":
      return "scheduled_tasks";
    case "ManageMemory":
      return "memory";
    case "SearchKnowledge":
      return "knowledge";
    default:
      return null;
  }
}
function decodeToolPresentation(
  value: unknown,
  path: string,
): ToolView["presentation"] {
  if (value === null) return null;
  const itemRecord = record(value, path);
  const kind = enumValue(itemRecord.kind, `${path}.kind`, [
    "read",
    "write",
    "edit",
    "glob",
    "grep",
    "bash_output",
    "kill_shell",
    "web_search",
    "web_fetch",
    "skill",
    "scheduled_tasks",
    "memory",
    "knowledge",
  ] as const);
  switch (kind) {
    case "scheduled_tasks":
      return decodeScheduledTasksToolPresentation(value, path);
    case "memory":
      return decodeMemoryToolPresentation(value, path);
    case "knowledge":
      return decodeKnowledgeToolPresentation(value, path);
    case "read": {
      const item = object(value, path, ["kind", "target", "offset", "limit"]);
      return {
        kind,
        target: stringValue(item.target, `${path}.target`),
        offset:
          item.offset === null ? null : wireId(item.offset, `${path}.offset`),
        limit: item.limit === null ? null : wireId(item.limit, `${path}.limit`),
      };
    }
    case "skill":
    case "write":
    case "edit": {
      if (
        kind === "edit" &&
        Object.hasOwn(record(value, path), "lineChanges")
      ) {
        const item = object(value, path, ["kind", "target", "lineChanges"]);
        const counts = object(item.lineChanges, path, ["added", "removed"]);
        return {
          kind,
          target: stringValue(item.target, path),
          lineChanges: {
            added: nonNegativeNumber(counts.added, path),
            removed: nonNegativeNumber(counts.removed, path),
          },
        };
      }
      const item = object(value, path, ["kind", "target"]);
      return { kind, target: stringValue(item.target, `${path}.target`) };
    }
    case "glob": {
      const item = object(value, path, ["kind", "pattern", "scope"]);
      return {
        kind,
        pattern: stringValue(item.pattern, `${path}.pattern`),
        scope:
          item.scope === null ? null : stringValue(item.scope, `${path}.scope`),
      };
    }
    case "grep": {
      const item = object(value, path, ["kind", "pattern", "scope", "include"]);
      return {
        kind,
        pattern: stringValue(item.pattern, `${path}.pattern`),
        scope:
          item.scope === null ? null : stringValue(item.scope, `${path}.scope`),
        include:
          item.include === null
            ? null
            : stringValue(item.include, `${path}.include`),
      };
    }
    case "bash_output": {
      const item = object(value, path, ["kind", "jobId", "result"]);
      if (item.result === null)
        return {
          kind,
          jobId: stringValue(item.jobId, `${path}.jobId`),
          result: null,
        };
      const result = object(item.result, `${path}.result`, [
        "status",
        "stdout",
        "stderr",
        "stdoutIncomplete",
        "stderrIncomplete",
      ]);
      return {
        kind,
        jobId: stringValue(item.jobId, `${path}.jobId`),
        result: {
          status: enumValue(result.status, `${path}.result.status`, [
            "running",
            "exited",
            "killed",
          ] as const),
          stdout: stringValue(result.stdout, `${path}.result.stdout`),
          stderr: stringValue(result.stderr, `${path}.result.stderr`),
          stdoutIncomplete: booleanValue(
            result.stdoutIncomplete,
            `${path}.result.stdoutIncomplete`,
          ),
          stderrIncomplete: booleanValue(
            result.stderrIncomplete,
            `${path}.result.stderrIncomplete`,
          ),
        },
      };
    }
    case "kill_shell": {
      const item = object(value, path, ["kind", "jobId"]);
      return { kind, jobId: stringValue(item.jobId, `${path}.jobId`) };
    }
    case "web_search": {
      const item = object(value, path, ["kind", "query"]);
      return { kind, query: stringValue(item.query, `${path}.query`) };
    }
    case "web_fetch": {
      const item = object(value, path, ["kind", "url", "prompt", "result"]);
      const prompt =
        item.prompt === null
          ? null
          : stringValue(item.prompt, `${path}.prompt`);
      if (item.result === null)
        return {
          kind,
          url: stringValue(item.url, `${path}.url`),
          prompt,
          result: null,
        };
      const result = object(item.result, `${path}.result`, [
        "url",
        "bytes",
        "content",
      ]);
      return {
        kind,
        url: stringValue(item.url, `${path}.url`),
        prompt,
        result: {
          url: stringValue(result.url, `${path}.result.url`),
          bytes:
            result.bytes === null
              ? null
              : wireId(result.bytes, `${path}.result.bytes`),
          content: stringValue(result.content, `${path}.result.content`),
        },
      };
    }
  }
}
function decodeBashPresentation(
  value: unknown,
  path: string,
): ToolView["bash"] {
  if (value === null) return null;
  const item = object(value, path, ["command", "description", "result"]);
  const command =
    item.command === null ? null : stringValue(item.command, `${path}.command`);
  const description =
    item.description === null
      ? null
      : stringValue(item.description, `${path}.description`);
  if (command === null && description !== null)
    fail(path, "description requires a parsed command");
  if (item.result === null) return { command, description, result: null };
  const result = object(item.result, `${path}.result`, [
    "exitCode",
    "stdout",
    "stderr",
    "stdoutIncomplete",
    "stderrIncomplete",
  ]);
  const exitCode = numberValue(result.exitCode, `${path}.result.exitCode`);
  if (
    !Number.isInteger(exitCode) ||
    exitCode < -2147483648 ||
    exitCode > 2147483647
  )
    fail(path, "expected i32 exit code");
  return {
    command,
    description,
    result: {
      exitCode,
      stdout: stringValue(result.stdout, `${path}.result.stdout`),
      stderr: stringValue(result.stderr, `${path}.result.stderr`),
      stdoutIncomplete: booleanValue(
        result.stdoutIncomplete,
        `${path}.result.stdoutIncomplete`,
      ),
      stderrIncomplete: booleanValue(
        result.stderrIncomplete,
        `${path}.result.stderrIncomplete`,
      ),
    },
  };
}
function decodeRefusedInput(
  value: unknown,
  path: string,
): NonNullable<RunView["refusedInput"]> {
  const item = object(value, path, [
    "kind",
    "returned",
    "replacedTurnGone",
    "goBackTo",
  ]);
  const kind = enumValue(item.kind, `${path}.kind`, [
    "message_too_long",
    "earlier_message_too_long",
  ] as const);
  const goBackTo =
    item.goBackTo === null
      ? null
      : positiveU64WireId(item.goBackTo, `${path}.goBackTo`);
  if (goBackTo !== null && kind !== "earlier_message_too_long")
    fail(`${path}.goBackTo`, "no earlier message is in the way");
  return {
    kind,
    returned: booleanValue(item.returned, `${path}.returned`),
    replacedTurnGone: booleanValue(
      item.replacedTurnGone,
      `${path}.replacedTurnGone`,
    ),
    goBackTo,
  };
}
function decodeModelError(value: unknown, path: string): RunModelError | null {
  if (value === null) return null;
  const item = object(value, path, [
    "agentRunId",
    "category",
    "message",
    "code",
    "type",
    "requestId",
    "httpStatus",
    "retry",
    "retryAfterMs",
    "attempts",
    "truncated",
    "hostRedacted",
    "hostTruncated",
    "source",
  ]);
  const bounded = (value: unknown, name: string, limit: number) => {
    const text = stringValue(value, `${path}.${name}`);
    if (new TextEncoder().encode(text).length > limit)
      fail(`${path}.${name}`, "model error text exceeds capacity");
    return text;
  };
  const optionalText = (name: string) =>
    item[name] === null ? null : bounded(item[name], name, 128);
  const status =
    item.httpStatus === null
      ? null
      : numberValue(item.httpStatus, `${path}.httpStatus`);
  if (status !== null && (status < 0 || status > 65535))
    fail(`${path}.httpStatus`, "expected u16");
  const result: RunModelError = {
    agentRunId: positiveU64WireId(item.agentRunId, `${path}.agentRunId`),
    category: enumValue(
      item.category,
      `${path}.category`,
      modelErrorCategories,
    ),
    message: bounded(item.message, "message", 1024),
    code: optionalText("code"),
    type: optionalText("type"),
    requestId: optionalText("requestId"),
    httpStatus: status,
    retry: enumValue(item.retry, `${path}.retry`, [
      "retryable",
      "not_retryable",
      "unknown",
    ] as const),
    retryAfterMs:
      item.retryAfterMs === null
        ? null
        : u64WireInteger(item.retryAfterMs, `${path}.retryAfterMs`),
    attempts: u64WireInteger(item.attempts, `${path}.attempts`),
    truncated: booleanValue(item.truncated, `${path}.truncated`),
    hostRedacted: booleanValue(item.hostRedacted, `${path}.hostRedacted`),
    hostTruncated: booleanValue(item.hostTruncated, `${path}.hostTruncated`),
    source: nullableEnum(item.source, `${path}.source`, [
      "metask",
      "custom_provider",
    ] as const),
  };
  if (BigInt(result.attempts) > 4294967295n)
    fail(`${path}.attempts`, "expected u32");
  if (result.attempts === "0" && result.httpStatus !== null)
    fail(`${path}.attempts`, "an answered request was attempted");
  if (!result.message && !result.hostRedacted && !result.hostTruncated)
    fail(`${path}.message`, "expected model failure message");
  return result;
}

const maxEnvironmentFaultTextBytes = 64;

function decodeEnvironmentFault(
  value: unknown,
  path: string,
): RunEnvironmentFault | null {
  if (value === null) return null;
  const item = object(value, path, [
    "kind",
    "connectorNamespace",
    "tool",
    "code",
  ]);
  const text = (name: string, required: boolean) => {
    const result = stringValue(item[name], `${path}.${name}`);
    const bytes = new TextEncoder().encode(result).length;
    if ((required && bytes === 0) || bytes > maxEnvironmentFaultTextBytes)
      fail(`${path}.${name}`, "environment fault text exceeds its bounds");
    return result;
  };
  const result: RunEnvironmentFault = {
    kind: enumValue(item.kind, `${path}.kind`, runEnvironmentFaultKinds),
    connectorNamespace:
      item.connectorNamespace === null
        ? null
        : text("connectorNamespace", true),
    tool: text("tool", true),
    code: text("code", false),
  };
  if ((result.kind === "connector") !== (result.connectorNamespace !== null))
    fail(path, "only a connector fault names a connector");
  return result;
}

/**
 * The one guidance the Host gives each first-party reason (`runFeedback` in
 * src/product/task/policy.zig). A Metask page to open never comes without its
 * reason.
 */
const providerReasonGuidance: Record<
  (typeof runProviderReasons)[number],
  (typeof runGuidances)[number]
> = {
  metask_insufficient_balance: "recharge",
  metask_account_suspended: "none",
  metask_vip_level_required: "membership",
  metask_concurrency_limited: "none",
};

function decodeRunTerminal(value: unknown, path: string): RunView["terminal"] {
  return value === null
    ? null
    : (() => {
        const terminalItem = object(value, `${path}`, [
          "outcome",
          "cause",
          "diagnosticDisposition",
          "modelError",
          "environmentFault",
          "recordingIncomplete",
          "feedback",
          "executionLoss",
        ]);
        const feedbackPath = path + ".feedback";
        const feedbackRecord = record(terminalItem.feedback, feedbackPath);
        const feedback = object(terminalItem.feedback, feedbackPath, [
          "guidance",
          "reason",
          ...(Object.hasOwn(feedbackRecord, "retryUnsent")
            ? ["retryUnsent"]
            : []),
          ...(Object.hasOwn(feedbackRecord, "collapseDetails")
            ? ["collapseDetails"]
            : []),
        ]);
        if (
          Object.hasOwn(feedback, "retryUnsent") &&
          (feedback.retryUnsent !== true ||
            terminalItem.outcome !== "failed" ||
            !["admission_budget_unknown", "conversation_too_large"].includes(
              String(terminalItem.cause),
            ))
        )
          fail(feedbackPath, "Retry requires a budget-refused input");
        if (
          Object.hasOwn(feedback, "collapseDetails") &&
          feedback.collapseDetails !== true
        )
          fail(feedbackPath, "collapseDetails must be true when present");
        const result = {
          feedback: {
            ...(feedback.retryUnsent === true
              ? { retryUnsent: true as const }
              : {}),
            ...(feedback.collapseDetails === true
              ? { collapseDetails: true as const }
              : {}),
            guidance: enumValue(
              feedback.guidance,
              feedbackPath + ".guidance",
              runGuidances,
            ),
            reason: nullableEnum(
              feedback.reason,
              feedbackPath + ".reason",
              runProviderReasons,
            ),
          },
          executionLoss: nullableEnum(
            terminalItem.executionLoss,
            `${path}.executionLoss`,
            executionLosses,
          ),
          recordingIncomplete: booleanValue(
            terminalItem.recordingIncomplete,
            `${path}.recordingIncomplete`,
          ),
          outcome: enumValue(
            terminalItem.outcome,
            `${path}.outcome`,
            runOutcomes,
          ),
          cause: nullableEnum(terminalItem.cause, `${path}.cause`, runCauses),
          diagnosticDisposition: enumValue(
            terminalItem.diagnosticDisposition,
            `${path}.diagnosticDisposition`,
            ["absent", "withheld"] as const,
          ),
          modelError: decodeModelError(
            terminalItem.modelError,
            `${path}.modelError`,
          ),
          environmentFault: decodeEnvironmentFault(
            terminalItem.environmentFault,
            `${path}.environmentFault`,
          ),
        };
        const { guidance, reason } = result.feedback;
        // The rule history's triggers and the Host's restore hold too
        // (src/product/task/execution_loss_terminals.fixture).
        if (
          result.executionLoss !== null &&
          (result.outcome !== "interrupted" || result.cause !== "session_close")
        )
          fail(
            `${path}.executionLoss`,
            "an execution loss belongs to a turn its process took",
          );
        if (
          result.environmentFault !== null &&
          (result.outcome !== "failed" ||
            result.cause !== "environment_unavailable")
        )
          fail(
            `${path}.environmentFault`,
            "an environment fault belongs to the environment breaker",
          );
        if (
          (guidance === "review_connector") !==
            (result.environmentFault?.kind === "connector") ||
          (guidance === "review_workspace") !==
            (result.environmentFault?.kind === "working_directory")
        )
          fail(feedbackPath, "environment guidance must match its fault");
        const conversationLimit =
          (result.cause === "conversation_too_large" &&
            (result.outcome === "failed" || result.outcome === "stopped")) ||
          (result.cause === "admission_budget_unknown" &&
            result.outcome === "failed");
        if ((guidance === "compact_conversation") !== conversationLimit)
          fail(
            feedbackPath,
            "Conversation budget guidance must match the terminal outcome",
          );
        if (
          reason !== null &&
          (result.outcome !== "failed" ||
            result.cause !== "provider_failure" ||
            result.modelError?.source !== "metask")
        )
          fail(
            feedbackPath + ".reason",
            "provider reason requires a primary Metask model error",
          );
        if (
          reason === null
            ? guidance === "recharge" || guidance === "membership"
            : guidance !== providerReasonGuidance[reason]
        )
          fail(feedbackPath, "guidance must match its provider reason");
        if (
          (guidance === "account_settings" || guidance === "model_settings") &&
          (result.outcome !== "failed" ||
            result.cause !== "provider_failure" ||
            result.modelError === null)
        )
          fail(
            feedbackPath,
            "settings guidance requires a primary model error",
          );
        if (
          guidance === "account_settings" &&
          (result.modelError?.source !== "metask" ||
            (result.modelError.category !== "authentication" &&
              result.modelError.category !== "payment_required"))
        )
          fail(
            feedbackPath,
            "account guidance requires a Metask authentication or payment error",
          );
        if (
          guidance === "model_settings" &&
          (result.modelError?.source !== "custom_provider" ||
            result.modelError.category !== "authentication")
        )
          fail(
            feedbackPath,
            "model guidance requires a Custom Provider authentication error",
          );
        if (
          result.feedback.collapseDetails === true &&
          (result.outcome !== "failed" ||
            result.cause !== "provider_failure" ||
            result.modelError === null)
        )
          fail(feedbackPath, "collapseDetails requires a primary model error");
        return result;
      })();
}
function decodeRunOutput(value: unknown, path: string): RunView["output"] {
  const outputItem = object(value, path, [
    "commentary",
    "response",
    "responseKind",
    "provisional",
    "redacted",
    "provisionalRedacted",
  ]);
  const commentary = arrayValue(
    outputItem.commentary,
    `${path}.commentary`,
    stringValue,
  );
  if (commentary.length > maxCommentarySegmentsPerRun)
    fail(`${path}.commentary`, "too many commentary segments");
  const output = {
    commentary,
    response: stringValue(outputItem.response, `${path}.response`),
    responseKind: nullableEnum(
      outputItem.responseKind,
      `${path}.responseKind`,
      ["final", "partial"] as const,
    ),
    provisional: stringValue(outputItem.provisional, `${path}.provisional`),
    redacted: booleanValue(outputItem.redacted, `${path}.redacted`),
    provisionalRedacted: booleanValue(
      outputItem.provisionalRedacted,
      `${path}.provisionalRedacted`,
    ),
  };
  return output;
}
/** A Run's submission time, shared by the loaded Run and its manifest entry. */
function decodeSubmittedAtUnixMs(value: unknown, path: string): string | null {
  const submittedAtUnixMs = value === null ? null : wireId(value, path);
  if (
    submittedAtUnixMs !== null &&
    (submittedAtUnixMs === "0" ||
      submittedAtUnixMs.length > 16 ||
      (submittedAtUnixMs.length === 16 &&
        submittedAtUnixMs > "8640000000000000"))
  )
    fail(path, "expected a displayable non-zero Unix millisecond timestamp");
  return submittedAtUnixMs;
}
function processAnchor(value: unknown, path: string) {
  const n = nonNegativeNumber(value, path);
  if (n > maxCommentarySegmentsPerRun + 1)
    fail(path, "anchor exceeds output capacity");
  return n;
}

/** The step a process line names, and the connector its tool belongs to. */
function decodeProcessStep(
  tool: Record<string, unknown>,
  path: string,
): ProcessStep {
  const kind = enumValue(tool.kind, path, processToolKinds);
  const connectorNamespace =
    tool.connectorNamespace === null
      ? null
      : nonEmptyString(tool.connectorNamespace, path);
  if (connectorNamespace !== null && kind !== "mcp")
    fail(path, "only a connector's tool has a connector");
  return {
    order: positiveU64WireId(tool.order, path),
    kind,
    target: tool.target === null ? null : stringValue(tool.target, path),
    connectorNamespace,
  };
}

function decodeToolCounts(value: unknown, path: string) {
  const counts: Partial<Record<ProcessToolKind, number>> = {};
  for (const [key, count] of Object.entries(record(value, path))) {
    const kind = enumValue(key, path, processToolKinds);
    counts[kind] = nonNegativeNumber(count, path);
    if (counts[kind] === 0) fail(path, "expected a nonempty tool category");
  }
  return counts;
}

function decodeRunProcess(value: unknown, path: string): RunProcess {
  const hasLive = Object.hasOwn(record(value, path), "thinkingLive");
  const obj = object(value, path, [
    "revision",
    "segments",
    ...(hasLive ? ["thinkingLive"] : []),
  ]);
  let previous = 0n;
  const segments = arrayValue(obj.segments, path, (v, p) => {
    const s = object(v, p, [
      "afterOutputCount",
      "firstOrder",
      "lastOrder",
      "tools",
      "completed",
      "changedFiles",
      "lastTool",
      "failed",
      "thinking",
      "thinkingElapsedMs",
      "unfinished",
      "runningCount",
      "running",
    ]);
    const firstOrder = positiveU64WireId(s.firstOrder, p);
    const lastOrder = positiveU64WireId(s.lastOrder, p);
    if (
      BigInt(firstOrder) <= previous ||
      BigInt(lastOrder) < BigInt(firstOrder)
    )
      fail(p, "process segments must follow activity order");
    previous = BigInt(lastOrder);
    const tools = decodeToolCounts(s.tools, p);
    const toolCount = Object.values(tools).reduce((sum, n) => sum + n, 0);
    const completed = decodeToolCounts(s.completed, p);
    const changedFiles = arrayValue(s.changedFiles, p, (value, at) => {
      const file = object(value, at, ["kind", "path"]);
      return {
        kind: enumValue(file.kind, at, ["write", "edit"] as const),
        path: nonEmptyString(file.path, at),
      };
    });
    const last =
      s.lastTool === null
        ? null
        : object(s.lastTool, p, [
            "order",
            "kind",
            "target",
            "connectorNamespace",
            "state",
          ]);
    const lastTool =
      last === null
        ? null
        : {
            ...decodeProcessStep(last, p),
            state: enumValue(last.state, p, [
              "running",
              "completed",
              "failed",
            ] as const),
          };
    /** A step of this group: within its orders, of a kind it counts. */
    const belongs = (step: ProcessStep) =>
      BigInt(step.order) >= BigInt(firstOrder) &&
      BigInt(step.order) <= BigInt(lastOrder) &&
      Boolean(tools[step.kind]);
    const failed = nonNegativeNumber(s.failed, p);
    const unfinished = nonNegativeNumber(s.unfinished, p);
    const thinking = nonNegativeNumber(s.thinking, p);
    const thinkingElapsedMs = nullableWireId(s.thinkingElapsedMs, p);
    if (
      failed + unfinished > toolCount ||
      (!thinking && (thinkingElapsedMs !== "0" || !toolCount)) ||
      (lastTool === null) !== (toolCount === 0) ||
      (lastTool &&
        (!belongs(lastTool) || (lastTool.state === "failed" && !failed)))
    )
      fail(p, "invalid process group");
    if (
      processToolKinds.some(
        (kind) => (completed[kind] ?? 0) > (tools[kind] ?? 0),
      ) ||
      Object.values(completed).reduce((sum, n) => sum + n, 0) >
        toolCount - failed
    )
      fail(p, "more steps succeeded than the group holds");
    if (
      changedFiles.length > 2 ||
      (changedFiles.length &&
        (["write", "edit"] as const).some(
          (kind) =>
            changedFiles.filter((file) => file.kind === kind).length !==
            (completed[kind] ?? 0),
        ))
    )
      fail(p, "changed files must be named together or not at all");
    const r =
      s.running === null
        ? null
        : object(s.running, p, [
            "order",
            "kind",
            "target",
            "connectorNamespace",
            "startedAtMs",
          ]);
    const running =
      r === null
        ? null
        : {
            ...decodeProcessStep(r, p),
            startedAtMs: decodeSubmittedAtUnixMs(r.startedAtMs, p),
          };
    const runningCount = nonNegativeNumber(s.runningCount, p);
    if (
      runningCount > toolCount ||
      (running === null) !== (runningCount === 0) ||
      (running && !belongs(running))
    )
      fail(p, "invalid running tool");
    return {
      afterOutputCount: processAnchor(s.afterOutputCount, p),
      firstOrder,
      lastOrder,
      tools,
      failed,
      unfinished,
      thinking,
      completed,
      changedFiles,
      lastTool,
      thinkingElapsedMs,
      runningCount,
      running,
    };
  });
  const result: RunProcess = { revision: wireId(obj.revision, path), segments };
  if (hasLive) {
    const live = object(obj.thinkingLive, path, [
      "order",
      "tail",
      "startedAtMs",
    ]);
    result.thinkingLive = {
      order: positiveU64WireId(live.order, path),
      tail: stringValue(live.tail, path),
      startedAtMs: decodeSubmittedAtUnixMs(live.startedAtMs, path),
    };
  }
  return result;
}

function decodeProcessEntry(
  value: unknown,
  path: string,
): ToolView | ThinkingView {
  if (record(value, path).kind !== "thinking")
    return decodeToolEntry(value, path, true);
  const cut = Object.hasOwn(record(value, path), "transportTruncated");
  const b = object(value, path, [
    "kind",
    "order",
    "afterOutputCount",
    "text",
    "redacted",
    "truncated",
    "elapsedMs",
    ...(cut ? ["transportTruncated"] : []),
  ]);
  if (cut && b.transportTruncated !== true)
    fail(path, "expected transportTruncated true");
  return {
    kind: "thinking",
    order: positiveU64WireId(b.order, path),
    afterOutputCount: processAnchor(b.afterOutputCount, path),
    text: stringValue(b.text, path),
    redacted: booleanValue(b.redacted, path),
    truncated: booleanValue(b.truncated, path),
    elapsedMs: b.elapsedMs === null ? null : wireId(b.elapsedMs, path),
    ...(cut ? { transportTruncated: true as const } : {}),
  };
}

function decodeRunToolLog(value: unknown, path: string): RunToolLog {
  const item = object(value, path, ["count", "revision"]);
  return {
    count: wireId(item.count, `${path}.count`),
    revision: wireId(item.revision, `${path}.revision`),
  };
}
function decodeRunFileReferences(
  value: unknown,
  path: string,
): RunFileReferences {
  const item = object(value, path, ["links", "linksComplete"]);
  const links = arrayValue(item.links, `${path}.links`, decodeRunFileLink);
  const paths = new Set<string>();
  for (const reference of links) {
    if (reference.displayPath === "")
      fail(path, "run links are references with a display path");
    if (paths.has(reference.displayPath))
      fail(path, "run links carry one reference per display path");
    paths.add(reference.displayPath);
  }
  return {
    links,
    linksComplete: booleanValue(item.linksComplete, `${path}.linksComplete`),
  };
}
/** One page of `metawork.tasks.process`, in activity order after `afterOrder`. */
function decodeSharedMessagePart(
  value: unknown,
  path: string,
): SharedMessagePart {
  const kind = enumValue(record(value, path).kind, `${path}.kind`, [
    "text",
    "tool_use",
    "tool_result",
    "image",
    "unknown",
  ] as const);
  const text = (item: JsonObject, name: string) =>
    stringValue(item[name], `${path}.${name}`);
  switch (kind) {
    case "text": {
      const item = object(value, path, ["kind", "text"]);
      return { kind, text: text(item, "text") };
    }
    case "tool_use": {
      const item = object(value, path, ["kind", "id", "name", "input"]);
      return {
        kind,
        id: text(item, "id"),
        name: text(item, "name"),
        input: text(item, "input"),
      };
    }
    case "tool_result": {
      const item = object(value, path, ["kind", "id", "content", "failed"]);
      return {
        kind,
        id: text(item, "id"),
        content: text(item, "content"),
        failed: booleanValue(item.failed, `${path}.failed`),
      };
    }
    default:
      object(value, path, ["kind"]);
      return { kind };
  }
}
export function decodeSharedMessagesPage(
  value: unknown,
  from: number,
): SharedMessagesPage {
  const path = "$sharedMessages";
  const item = object(value, path, [
    "generation",
    "requestId",
    "state",
    "securityEpoch",
    "first",
    "messages",
    "next",
  ]);
  let previous = from - 1;
  const messages = arrayValue(
    item.messages,
    `${path}.messages`,
    (entry, entryPath): SharedMessage => {
      const message = object(entry, entryPath, [
        "index",
        "role",
        "truncated",
        "parts",
      ]);
      const index = countValue(message.index, `${entryPath}.index`);
      if (index <= previous) fail(entryPath, "messages out of order");
      previous = index;
      return {
        index,
        role: enumValue(message.role, `${entryPath}.role`, [
          "user",
          "assistant",
          "other",
        ] as const),
        truncated: booleanValue(message.truncated, `${entryPath}.truncated`),
        parts: arrayValue(
          message.parts,
          `${entryPath}.parts`,
          decodeSharedMessagePart,
        ),
      };
    },
  );
  const next =
    item.next === null ? null : countValue(item.next, `${path}.next`);
  // A page that names a next one has moved on, so reading always ends.
  if (next !== null && next <= previous) fail(path, "page does not advance");
  if (next !== null && messages.length === 0)
    fail(path, "page does not advance");
  return {
    generation: positiveWireId(item.generation, `${path}.generation`),
    requestId: positiveWireId(item.requestId, `${path}.requestId`),
    state: enumValue(item.state, `${path}.state`, ["ready", "stale"] as const),
    first: countValue(item.first, `${path}.first`),
    messages,
    next,
  };
}
export function decodeRunProcessPage(
  value: unknown,
  afterOrder: string,
): RunProcessPage {
  const path = "$runProcess";
  const item = object(value, path, [
    "generation",
    "requestId",
    "state",
    "securityEpoch",
    "revision",
    "total",
    "entries",
    "nextAfterOrder",
  ]);
  const state = enumValue(item.state, `${path}.state`, [
    "ready",
    "missing",
  ] as const);
  const entries = arrayValue(
    item.entries,
    path + ".entries",
    decodeProcessEntry,
  );
  if (state === "missing" && entries.length !== 0)
    fail(path, "a missing Run carries no Tool records");
  let previous = BigInt(afterOrder);
  const ids = new Set<string>();
  for (const tool of entries) {
    const order = BigInt(tool.order);
    if (order <= previous)
      fail(path, "Tool records follow activity order after the cursor");
    if ("id" in tool && ids.has(tool.id))
      fail(path, "Tool identities are unique in a page");
    if ("id" in tool) ids.add(tool.id);
    previous = order;
  }
  const nextAfterOrder =
    item.nextAfterOrder === null
      ? null
      : positiveWireId(item.nextAfterOrder, `${path}.nextAfterOrder`);
  if (
    nextAfterOrder !== null &&
    (entries.length === 0 || entries.at(-1)!.order !== nextAfterOrder)
  )
    fail(path, "a continued page ends at its cursor");
  return {
    generation: positiveWireId(item.generation, `${path}.generation`),
    requestId: positiveWireId(item.requestId, `${path}.requestId`),
    state,
    securityEpoch: positiveWireId(item.securityEpoch, `${path}.securityEpoch`),
    revision: wireId(item.revision, `${path}.revision`),
    total: wireId(item.total, `${path}.total`),
    entries,
    nextAfterOrder,
  };
}
const instructionUseStates = [
  "applied",
  "absent",
  "empty",
  "unreadable",
  "rejected",
  "update_failed",
  "unavailable",
  "not_installed",
] as const;
const instructionUnreadableReasons = [
  "access_denied",
  "not_regular_file",
  "outside_workspace",
  "not_utf8",
  "invalid_path",
  "io_error",
] as const;

function decodeInstructionUse(
  item: Record<string, unknown>,
  path: string,
): InstructionUse {
  const state = enumValue(item.state, `${path}.state`, instructionUseStates);
  const truncated = booleanValue(item.truncated, `${path}.truncated`);
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, `${path}.reason`, instructionUnreadableReasons);
  if ((state === "unreadable") !== (reason !== null))
    fail(path, "an unreadable instruction file must say why, and only it");
  // Only a file that was read can have been cut.
  if (
    truncated &&
    state !== "applied" &&
    state !== "rejected" &&
    state !== "update_failed" &&
    state !== "not_installed"
  )
    fail(path, "only a read instruction file can be truncated");
  return { state, truncated, reason };
}

function decodeRunInstructions(
  value: unknown,
  path: string,
): RunInstructions | null {
  if (value === null) return null;
  const item = object(value, path, ["global", "project"]);
  const global = decodeInstructionUse(
    object(item.global, `${path}.global`, ["state", "truncated", "reason"]),
    `${path}.global`,
  );
  if (item.project === null) return { global, project: null };
  const projectItem = object(item.project, `${path}.project`, [
    "path",
    "state",
    "truncated",
    "reason",
  ]);
  const project = decodeInstructionUse(projectItem, `${path}.project`);
  // A working directory always has a home for its project file.
  if (project.state === "unavailable")
    fail(`${path}.project`, "a project instruction file cannot be unavailable");
  return {
    global,
    project: {
      ...project,
      path:
        projectItem.path === null
          ? null
          : stringValue(projectItem.path, `${path}.project.path`),
    },
  };
}

function decodeRunMemory(value: unknown, path: string): RunMemory | null {
  if (value === null) return null;
  const state = enumValue(record(value, path).state, `${path}.state`, [
    "off",
    "applied",
    "unavailable",
  ] as const);
  switch (state) {
    case "off":
      object(value, path, ["state"]);
      return { state };
    case "applied": {
      const item = object(value, path, [
        "state",
        "global",
        "project",
        "omitted",
        "reinstalled",
      ]);
      const count = (entry: unknown, at: string) => {
        const number = numberValue(entry, at);
        if (!Number.isInteger(number) || number < 0)
          fail(at, "expected a count");
        return number;
      };
      return {
        state,
        global: count(item.global, `${path}.global`),
        project: count(item.project, `${path}.project`),
        omitted: count(item.omitted, `${path}.omitted`),
        reinstalled: booleanValue(item.reinstalled, `${path}.reinstalled`),
      };
    }
    case "unavailable": {
      const item = object(value, path, ["state", "reason"]);
      return {
        state,
        reason: enumValue(item.reason, `${path}.reason`, [
          "store",
          "not_installed",
        ] as const),
      };
    }
  }
}

function decodeExecutionStatus(value: unknown, path: string): ExecutionStatus {
  const refused =
    typeof value === "object" &&
    value !== null &&
    Object.hasOwn(value, "refusal");
  const item = object(value, path, [
    "availability",
    "restartAvailable",
    ...(refused ? ["refusal"] : []),
  ]);
  const result: ExecutionStatus = {
    availability: enumValue(
      item.availability,
      `${path}.availability`,
      executionAvailabilities,
    ),
    restartAvailable: booleanValue(
      item.restartAvailable,
      `${path}.restartAvailable`,
    ),
    ...(refused
      ? {
          refusal: enumValue(
            item.refusal,
            `${path}.refusal`,
            executionRefusals,
          ),
        }
      : {}),
  };
  if (refused && result.availability !== "paused")
    fail(path, "a refusal pauses starts");
  if (result.availability === "available" && result.restartAvailable)
    fail(path, "nothing holds starts back, so there is nothing to restart");
  return result;
}

function decodeRunRecovery(value: unknown, path: string): RunRecovery | null {
  if (value === null) return null;
  const item = object(value, path, ["action", "blocker"]);
  if (item.action === "retry" || item.action === "continue") {
    if (item.blocker !== null)
      fail(`${path}.blocker`, "an offered recovery has no blocker");
    return { action: item.action, blocker: null };
  }
  if (item.action !== null) fail(`${path}.action`, "unknown recovery action");
  return {
    action: null,
    blocker: enumValue(item.blocker, `${path}.blocker`, recoveryBlockers),
  };
}

function decodeRun(value: unknown, path: string): RunView {
  const fileReferences = Object.hasOwn(record(value, path), "fileReferences");
  const refusedInput = Object.hasOwn(record(value, path), "refusedInput");
  const leftConversation = Object.hasOwn(
    record(value, path),
    "leftConversation",
  );
  const mediaJobs = Object.hasOwn(record(value, path), "mediaJobs");
  const item = object(value, path, [
    ...(mediaJobs ? ["mediaJobs"] : []),
    ...(leftConversation ? ["leftConversation"] : []),
    ...(refusedInput ? ["refusedInput"] : []),
    "elapsedMs",
    "submittedAtUnixMs",
    "finishedAtUnixMs",
    "instructions",
    "memory",
    "id",
    "conversationCoverage",
    "editAdmitted",
    "recovery",
    "forgotten",
    "contextCompacted",
    "phase",
    "permissionProfile",
    "permissionInteraction",
    "execution",
    "input",
    "submission",
    "additionalInputs",
    "output",
    "activity",
    "terminal",
    "usage",
    "toolLog",
    "process",
    ...(fileReferences ? ["fileReferences"] : []),
    "fileChanges",
    "outputs",
  ]);
  const executionItem = object(item.execution, `${path}.execution`, [
    "generation",
    "protocol",
    "model",
  ]);
  const execution = {
    generation: positiveWireId(
      executionItem.generation,
      `${path}.execution.generation`,
    ),
    protocol: enumValue(
      executionItem.protocol,
      `${path}.execution.protocol`,
      protocols,
    ),
    model: stringValue(executionItem.model, `${path}.execution.model`),
  };
  const usage = object(item.usage, `${path}.usage`, [
    "input",
    "output",
    "cacheRead",
    "cacheCreation",
  ]);
  const phase = enumValue(item.phase, `${path}.phase`, runPhases);
  const terminal = decodeRunTerminal(item.terminal, `${path}.terminal`);
  const input = decodeRunInput(item.input, `${path}.input`);
  validateRunTerminalState(phase, terminal, path);
  const recovery = decodeRunRecovery(item.recovery, `${path}.recovery`);
  if (recovery !== null && terminal === null)
    fail(`${path}.recovery`, "only an ended turn offers a recovery");
  const forgotten = booleanValue(item.forgotten, `${path}.forgotten`);
  if (
    forgotten &&
    (recovery !== null || item.conversationCoverage !== "excluded")
  )
    fail(
      `${path}.forgotten`,
      "only an excluded turn with no recovery is forgotten",
    );
  if (terminal?.cause === "provider_failure" && terminal.outcome !== "failed")
    fail(`${path}.terminal`, "provider failure must describe a failed Run");
  const output = decodeRunOutput(item.output, `${path}.output`);
  const activity = decodeRunActivity(item.activity, `${path}.activity`);
  const elapsedMs =
    item.elapsedMs === null
      ? null
      : wireId(item.elapsedMs, `${path}.elapsedMs`);
  if (
    elapsedMs !== null &&
    (elapsedMs.length > 20 ||
      (elapsedMs.length === 20 && elapsedMs > "18446744073709551615"))
  )
    fail(`${path}.elapsedMs`, "expected u64 elapsed milliseconds");
  const submittedAtUnixMs = decodeSubmittedAtUnixMs(
    item.submittedAtUnixMs,
    `${path}.submittedAtUnixMs`,
  );
  const finishedAtUnixMs =
    item.finishedAtUnixMs === null
      ? null
      : wireId(item.finishedAtUnixMs, `${path}.finishedAtUnixMs`);
  if (
    finishedAtUnixMs !== null &&
    (finishedAtUnixMs === "0" ||
      finishedAtUnixMs.length > 16 ||
      (finishedAtUnixMs.length === 16 && finishedAtUnixMs > "8640000000000000"))
  )
    fail(
      `${path}.finishedAtUnixMs`,
      "expected a displayable non-zero Unix millisecond timestamp",
    );
  const isTerminal = terminal !== null;
  if (!isTerminal && finishedAtUnixMs !== null)
    fail(path, "active Run cannot expose a finished time");
  if (isTerminal !== (activity === null))
    fail(path, "Run phase and activity must describe the same terminal state");
  if (phase === "queued" && activity?.kind !== "queued")
    fail(path, "queued Run must expose queued activity");
  if (phase === "waiting_ui" && activity?.kind !== "waiting_user")
    fail(path, "waiting Run must expose waiting_user activity");
  if (phase === "stopping" && activity?.kind !== "stopping")
    fail(path, "stopping Run must expose stopping activity");
  if (
    phase === "running" &&
    (activity?.kind === "queued" || activity?.kind === "stopping")
  )
    fail(path, "running Run cannot expose a phase-owned activity");
  if (output.responseKind === null && output.response !== "")
    fail(path, "unclassified output cannot publish a response");
  if (output.responseKind !== null && output.provisional !== "")
    fail(path, "classified response cannot retain provisional output");
  if (isTerminal && output.provisional !== "")
    fail(path, "terminal Run cannot retain provisional output");
  return {
    id: positiveWireId(item.id, `${path}.id`),
    conversationCoverage: enumValue(
      item.conversationCoverage,
      `${path}.conversationCoverage`,
      ["included", "excluded"] as const,
    ),
    editAdmitted: booleanValue(item.editAdmitted, `${path}.editAdmitted`),
    recovery,
    forgotten,
    ...(refusedInput
      ? {
          refusedInput: decodeRefusedInput(
            item.refusedInput,
            `${path}.refusedInput`,
          ),
        }
      : {}),
    ...(leftConversation
      ? {
          leftConversation: enumValue(
            item.leftConversation,
            `${path}.leftConversation`,
            ["rewound", "not_saved"] as const,
          ),
        }
      : {}),
    contextCompacted: booleanValue(
      item.contextCompacted,
      `${path}.contextCompacted`,
    ),
    phase,
    permissionProfile: enumValue(
      item.permissionProfile,
      `${path}.permissionProfile`,
      permissionProfiles,
    ),
    permissionInteraction: enumValue(
      item.permissionInteraction,
      `${path}.permissionInteraction`,
      permissionInteractions,
    ),
    execution,
    submission:
      item.submission === null
        ? null
        : decodeInputSubmission(item.submission, `${path}.submission`),
    input,
    additionalInputs: decodeAdditionalInputs(
      item.additionalInputs,
      `${path}.additionalInputs`,
    ),
    output,
    activity,
    elapsedMs,
    submittedAtUnixMs,
    finishedAtUnixMs,
    instructions: decodeRunInstructions(
      item.instructions,
      `${path}.instructions`,
    ),
    memory: decodeRunMemory(item.memory, `${path}.memory`),
    terminal,
    usage: {
      input: wireId(usage.input, `${path}.usage.input`),
      output: wireId(usage.output, `${path}.usage.output`),
      cacheRead: wireId(usage.cacheRead, `${path}.usage.cacheRead`),
      cacheCreation: wireId(usage.cacheCreation, `${path}.usage.cacheCreation`),
    },
    process: decodeRunProcess(item.process, path + ".process"),
    toolLog: decodeRunToolLog(item.toolLog, `${path}.toolLog`),
    ...(fileReferences
      ? {
          fileReferences: decodeRunFileReferences(
            item.fileReferences,
            `${path}.fileReferences`,
          ),
        }
      : {}),
    fileChanges: decodeRunFileChanges(item.fileChanges, `${path}.fileChanges`),
    outputs: decodeRunOutputs(item.outputs, `${path}.outputs`),
    ...(mediaJobs
      ? { mediaJobs: decodeMediaJobs(item.mediaJobs, `${path}.mediaJobs`) }
      : {}),
  };
}
function decodeMediaJobs(value: unknown, path: string) {
  const item = object(value, path, ["video", "audio"]);
  const counts = (kind: "video" | "audio"): LeftMediaCounts => {
    const left = object(item[kind], `${path}.${kind}`, [
      "making",
      "unanswered",
      "lost",
      "waitingForWorkspace",
      "savedWaitingForWorkspace",
    ]);
    return {
      making: countValue(left.making, `${path}.${kind}.making`),
      unanswered: countValue(left.unanswered, `${path}.${kind}.unanswered`),
      lost: countValue(left.lost, `${path}.${kind}.lost`),
      waitingForWorkspace: countValue(
        left.waitingForWorkspace,
        `${path}.${kind}.waitingForWorkspace`,
      ),
      savedWaitingForWorkspace: countValue(
        left.savedWaitingForWorkspace,
        `${path}.${kind}.savedWaitingForWorkspace`,
      ),
    };
  };
  return { video: counts("video"), audio: counts("audio") };
}
/**
 * A Run's own outputs, at most the Host's bound, then any earlier output it
 * updated: 64 files presented or added, and 64 saved by GenerateImage and
 * GenerateVideo together.
 */
const maxOutputsPerRun = 64 + 64;
function decodeRunOutputs(value: unknown, path: string): RunView["outputs"] {
  if (!Array.isArray(value)) fail(path, "expected outputs");
  const ids = new Set<string>();
  let own = 0;
  return value.map((raw, index) => {
    const itemPath = `${path}[${index}]`;
    const updated = Object.hasOwn(record(raw, itemPath), "updated");
    const renamed = Object.hasOwn(record(raw, itemPath), "replyPath");
    const item = object(raw, itemPath, [
      ...presentOutputFields(raw, itemPath),
      ...(updated ? ["updated"] : []),
      ...(renamed ? ["replyPath"] : []),
    ]);
    if (updated && item.updated !== true)
      fail(itemPath, "invalid output update flag");
    const output: OutputView = decodeOutputFields(item, itemPath);
    if (renamed) {
      output.replyPath = stringValue(item.replyPath, `${itemPath}.replyPath`);
      if (
        output.redacted ||
        output.replyPath === output.displayPath ||
        !outputPathValid(output.replyPath)
      )
        fail(itemPath, "invalid output reply path");
    }
    if (!updated && ++own > maxOutputsPerRun) fail(path, "too many outputs");
    if (ids.has(output.id))
      fail(itemPath, "invalid or repeated output identity");
    ids.add(output.id);
    return updated ? { ...output, updated: true as const } : output;
  });
}
const outputFields = [
  "id",
  "displayPath",
  "kind",
  "anchor",
  "sizeBytes",
  "contentVersion",
  "redacted",
] as const;
function presentOutputFields(raw: unknown, itemPath: string) {
  return Object.hasOwn(record(raw, itemPath), "open")
    ? ([...outputFields, "open"] as const)
    : outputFields;
}
/// One output, whatever made it. A kind is missing only beside a size, and a
/// size only for an image or a video, as the Host records them. Every size
/// comes with the version of the content it is of, unless the path is hidden.
function decodeOutputFields(item: Record<string, unknown>, itemPath: string) {
  const id = stringValue(item.id, `${itemPath}.id`);
  if (!/^[0-9a-f]{32}$/.test(id) || /^0+$/.test(id))
    fail(itemPath, "invalid output identity");
  const { displayPath, redacted, ...open } = decodeOutputPath(item, itemPath);
  const kind =
    item.kind === null
      ? null
      : enumValue(item.kind, `${itemPath}.kind`, outputKinds);
  const sizeBytes =
    item.sizeBytes === null
      ? null
      : u64WireInteger(item.sizeBytes, `${itemPath}.sizeBytes`);
  if (
    (kind === null && sizeBytes === null) ||
    (sizeBytes === null && kind === "file")
  )
    fail(itemPath, "an output names its kind or its bytes");
  const contentVersion =
    item.contentVersion === null
      ? null
      : stringValue(item.contentVersion, `${itemPath}.contentVersion`);
  if (
    contentVersion === null
      ? sizeBytes !== null && !redacted
      : sizeBytes === null || redacted || !/^[0-9a-f]{16}$/.test(contentVersion)
  )
    fail(itemPath, "invalid output content version");
  return {
    id,
    displayPath,
    kind,
    anchor:
      item.anchor === null
        ? null
        : decodePresentationAnchor(item.anchor, `${itemPath}.anchor`),
    sizeBytes,
    contentVersion,
    redacted,
    ...open,
  };
}
function outputPathValid(path: string): boolean {
  return (
    path.length > 0 &&
    new TextEncoder().encode(path).length <= 512 &&
    !/[\u0000-\u001f\u007f\\:<>"|?*]/.test(path) &&
    !path
      .split("/")
      .some(
        (part) => !part || part === "." || part === ".." || /[. ]$/.test(part),
      )
  );
}
/// Where an output is and whether the Host opens it.
function decodeOutputPath(item: Record<string, unknown>, itemPath: string) {
  const displayPath = stringValue(item.displayPath, `${itemPath}.displayPath`);
  const redacted = booleanValue(item.redacted, `${itemPath}.redacted`);
  if (redacted ? displayPath !== "" : !outputPathValid(displayPath))
    fail(itemPath, "invalid output display path");
  if (redacted && Object.hasOwn(item, "open"))
    fail(itemPath, "a hidden output cannot be opened");
  return {
    displayPath,
    redacted,
    ...(Object.hasOwn(item, "open")
      ? { open: enumValue(item.open, `${itemPath}.open`, fileOpenKinds) }
      : {}),
  };
}
/// The conversation's outputs: one entry per path, each in a Run this Task
/// has.
function decodeConversationOutputs(
  value: unknown,
  path: string,
  manifest: RunManifest[],
): ConversationOutputView[] {
  const runIds = new Set(manifest.map((run) => run.id));
  const ids = new Set<string>();
  const paths = new Set<string>();
  return arrayValue(value, path, (raw, itemPath): ConversationOutputView => {
    const item = object(raw, itemPath, [
      ...presentOutputFields(raw, itemPath),
      "runId",
    ]);
    const runId = positiveWireId(item.runId, `${itemPath}.runId`);
    const output = { ...decodeOutputFields(item, itemPath), runId };
    if (
      !runIds.has(runId) ||
      ids.has(output.id) ||
      (!output.redacted && paths.has(output.displayPath))
    )
      fail(itemPath, "unbound or repeated conversation output");
    ids.add(output.id);
    if (!output.redacted) paths.add(output.displayPath);
    return output;
  });
}
function decodeFileChange(value: unknown, path: string): FileChangeView {
  const change = object(value, path, [
    ...(Object.hasOwn(record(value, path), "outputRegistrationAdmitted")
      ? ["outputRegistrationAdmitted"]
      : []),
    "id",
    "order",
    "kind",
    "status",
    "displayPath",
    "fromDisplayPath",
    "beforeBytes",
    "afterBytes",
    "diffAvailable",
    "diffComplete",
    "redacted",
  ]);
  const kind = enumValue(change.kind, `${path}.kind`, [
    "created",
    "modified",
    "deleted",
    "moved",
  ] as const);
  const fromDisplayPath =
    change.fromDisplayPath === null
      ? null
      : stringValue(change.fromDisplayPath, `${path}.fromDisplayPath`);
  if ((kind === "moved") !== (fromDisplayPath !== null))
    fail(path, "moved changes alone require a source path");
  if (
    Object.hasOwn(change, "outputRegistrationAdmitted") &&
    (change.outputRegistrationAdmitted !== true ||
      change.redacted !== false ||
      change.status !== "applied" ||
      (kind !== "created" && kind !== "modified"))
  )
    fail(path, "invalid output registration eligibility");
  return {
    ...(change.outputRegistrationAdmitted === true
      ? { outputRegistrationAdmitted: true as const }
      : {}),
    id: stringValue(change.id, `${path}.id`),
    order: positiveWireId(change.order, `${path}.order`),
    kind,
    status: enumValue(change.status, `${path}.status`, [
      "applied",
      "partial",
    ] as const),
    displayPath: stringValue(change.displayPath, `${path}.displayPath`),
    fromDisplayPath,
    beforeBytes: wireId(change.beforeBytes, `${path}.beforeBytes`),
    afterBytes: wireId(change.afterBytes, `${path}.afterBytes`),
    diffAvailable: booleanValue(change.diffAvailable, `${path}.diffAvailable`),
    diffComplete: booleanValue(change.diffComplete, `${path}.diffComplete`),
    redacted: booleanValue(change.redacted, `${path}.redacted`),
  };
}
function decodeRunFileChanges(
  value: unknown,
  path: string,
): RunView["fileChanges"] {
  if (value === null) return null;
  const item = object(value, path, ["observation", "changes"]);
  const observation = enumValue(item.observation, `${path}.observation`, [
    "collecting",
    "complete",
    "incomplete",
  ] as const);
  const changes = arrayValue(item.changes, `${path}.changes`, decodeFileChange);
  return { observation, changes };
}
function decodeRunActivity(value: unknown, path: string): RunActivity | null {
  if (value === null) return null;
  const kind = stringValue(record(value, path).kind, `${path}.kind`);
  if ((simpleRunActivities as readonly string[]).includes(kind)) {
    const item = object(value, path, ["kind"]);
    return {
      kind: enumValue(item.kind, `${path}.kind`, simpleRunActivities),
    };
  }
  if (kind === "executing_tools") {
    const item = object(value, path, ["kind", "inFlight"]);
    return {
      kind,
      inFlight:
        item.inFlight === null
          ? null
          : positiveWireId(item.inFlight, `${path}.inFlight`),
    };
  }
  if (kind === "retrying_provider") {
    const item = object(value, path, ["kind", "attempt", "max", "delayMs"]);
    const attempt =
      item.attempt === null
        ? null
        : positiveWireId(item.attempt, `${path}.attempt`);
    const max =
      item.max === null ? null : positiveWireId(item.max, `${path}.max`);
    const delayMs =
      item.delayMs === null ? null : wireId(item.delayMs, `${path}.delayMs`);
    if (
      (attempt === null || max === null || delayMs === null) &&
      (attempt !== null || max !== null || delayMs !== null)
    )
      fail(path, "retry details must be either complete or absent");
    if (attempt !== null && max !== null && BigInt(attempt) > BigInt(max))
      fail(path, "retry attempt cannot exceed max");
    return { kind, attempt, max, delayMs };
  }
  return fail(`${path}.kind`, "unexpected Run activity");
}
function decodeConversationContext(value: unknown, path: string) {
  const item = object(value, path, ["usage", "pressure"]);
  const usage =
    item.usage === null
      ? null
      : (() => {
          const usageItem = object(item.usage, `${path}.usage`, [
            "usedTokens",
            "windowTokens",
          ]);
          return {
            usedTokens: wireId(
              usageItem.usedTokens,
              `${path}.usage.usedTokens`,
            ),
            windowTokens: positiveWireId(
              usageItem.windowTokens,
              `${path}.usage.windowTokens`,
            ),
          };
        })();
  const pressure =
    item.pressure === null
      ? null
      : (() => {
          const pressureItem = object(item.pressure, `${path}.pressure`, [
            "sourceRunId",
            "currentTokens",
            "warningThreshold",
            "autoCompactThreshold",
            "blockingLimit",
            "severity",
          ]);
          const result = {
            sourceRunId: positiveWireId(
              pressureItem.sourceRunId,
              `${path}.pressure.sourceRunId`,
            ),
            currentTokens: wireId(
              pressureItem.currentTokens,
              `${path}.pressure.currentTokens`,
            ),
            warningThreshold: positiveWireId(
              pressureItem.warningThreshold,
              `${path}.pressure.warningThreshold`,
            ),
            autoCompactThreshold: positiveWireId(
              pressureItem.autoCompactThreshold,
              `${path}.pressure.autoCompactThreshold`,
            ),
            blockingLimit: positiveWireId(
              pressureItem.blockingLimit,
              `${path}.pressure.blockingLimit`,
            ),
            severity: enumValue(
              pressureItem.severity,
              `${path}.pressure.severity`,
              ["warning", "critical"] as const,
            ),
          };
          const current = BigInt(result.currentTokens);
          const warning = BigInt(result.warningThreshold);
          const compact = BigInt(result.autoCompactThreshold);
          const blocking = BigInt(result.blockingLimit);
          if (!(
            warning <= compact &&
            compact <= blocking &&
            current >= warning
          ))
            fail(`${path}.pressure`, "context thresholds are inconsistent");
          if (current >= compact !== (result.severity === "critical"))
            fail(
              `${path}.pressure`,
              "context severity disagrees with pressure",
            );
          return result;
        })();
  return { usage, pressure };
}
function decodeCompact(value: unknown, path: string): CompactView {
  const item = object(value, path, [
    "operationId",
    "afterRunId",
    "conversationCoverage",
    "phase",
    "cause",
    "beforeContextTokens",
    "afterContextTokens",
    "usage",
  ]);
  const phase = enumValue(item.phase, `${path}.phase`, compactPhases);
  const cause = nullableEnum(item.cause, `${path}.cause`, compactCauses);
  const terminalFailure = phase === "aborted" || phase === "failed";
  if (terminalFailure !== (cause !== null))
    fail(path, "Compact phase and cause must describe the same terminal state");
  const usage = object(item.usage, `${path}.usage`, [
    "input",
    "output",
    "cacheRead",
    "cacheCreation",
  ]);
  return {
    operationId: positiveWireId(item.operationId, `${path}.operationId`),
    afterRunId: positiveWireId(item.afterRunId, `${path}.afterRunId`),
    conversationCoverage: enumValue(
      item.conversationCoverage,
      `${path}.conversationCoverage`,
      ["included", "excluded"] as const,
    ),
    phase,
    cause,
    beforeContextTokens: wireId(
      item.beforeContextTokens,
      `${path}.beforeContextTokens`,
    ),
    afterContextTokens: wireId(
      item.afterContextTokens,
      `${path}.afterContextTokens`,
    ),
    usage: {
      input: wireId(usage.input, `${path}.usage.input`),
      output: wireId(usage.output, `${path}.usage.output`),
      cacheRead: wireId(usage.cacheRead, `${path}.usage.cacheRead`),
      cacheCreation: wireId(usage.cacheCreation, `${path}.usage.cacheCreation`),
    },
  };
}
function validateRunTerminalState(
  phase: RunView["phase"],
  terminal: RunView["terminal"],
  path: string,
) {
  const outcome = terminal?.outcome ?? null;
  switch (phase) {
    case "queued":
    case "running":
    case "waiting_ui":
    case "stopping":
      if (outcome !== null)
        fail(path, "a non-terminal Run cannot have an outcome");
      return;
    case "completed":
      if (outcome !== "completed")
        fail(path, "completed Run phase and outcome must agree");
      return;
    case "stopped":
      if (outcome !== "stopped")
        fail(path, "stopped Run phase and outcome must agree");
      return;
    case "cancelled":
      if (outcome !== "cancelled")
        fail(path, "cancelled Run phase and outcome must agree");
      return;
    case "interrupted":
      if (outcome !== "interrupted")
        fail(path, "interrupted Run phase and outcome must agree");
      return;
    case "failed":
      if (outcome !== "failed" && outcome !== "dependency_contract_failure")
        fail(path, "failed Run phase and outcome must agree");
  }
}
function decodePermissionHistory(
  value: unknown,
  path: string,
): PermissionHistory {
  const item = object(value, path, [
    "requestId",
    "matchedRuleId",
    "toolNamespace",
    "toolName",
    "toolBinding",
    "canonicalArgumentsDigest",
    "decision",
    "source",
    "policyGeneration",
    "usedSessionRule",
    "callbackOutcome",
  ]);
  return {
    requestId: nonEmptyString(item.requestId, `${path}.requestId`),
    matchedRuleId: stringValue(item.matchedRuleId, `${path}.matchedRuleId`),
    toolNamespace: enumValue(item.toolNamespace, `${path}.toolNamespace`, [
      "builtin",
      "host",
      "mcp",
    ] as const),
    toolName: nonEmptyString(item.toolName, `${path}.toolName`),
    toolBinding: nonEmptyString(item.toolBinding, `${path}.toolBinding`),
    canonicalArgumentsDigest: stringValue(
      item.canonicalArgumentsDigest,
      `${path}.canonicalArgumentsDigest`,
    ),
    decision: enumValue(item.decision, `${path}.decision`, [
      "allow",
      "ask",
      "deny",
    ] as const),
    source: enumValue(item.source, `${path}.source`, permissionDecisionSources),
    policyGeneration: wireId(item.policyGeneration, `${path}.policyGeneration`),
    usedSessionRule: booleanValue(
      item.usedSessionRule,
      `${path}.usedSessionRule`,
    ),
    callbackOutcome: nullableEnum(
      item.callbackOutcome,
      `${path}.callbackOutcome`,
      permissionCallbackOutcomes,
    ),
  };
}
function decodePermissionReview(
  value: unknown,
  path: string,
): UiRecord["review"] {
  if (value === null) return null;
  const item = object(value, path, [
    "outcome",
    "cause",
    "reason",
    "durationMs",
    "usage",
  ]);
  const outcome = enumValue(item.outcome, `${path}.outcome`, [
    "allow_once",
    "deny",
    "needs_user",
    "failed",
    "not_started",
    "superseded",
  ] as const);
  const cause = nullableEnum(item.cause, `${path}.cause`, [
    "unavailable",
    "reviewer_concern",
    "rejection_limit",
    "context_incomplete",
    "timeout",
    "call_failed",
    "invalid_response",
    "capacity",
    "input_changed",
    "state_changed",
    "sensitive_location",
    "unverifiable_target",
  ] as const);
  const reason =
    item.reason === null ? null : nonEmptyString(item.reason, `${path}.reason`);
  if (
    (reason !== null &&
      (new TextEncoder().encode(reason).length > 512 ||
        reason.trim().length === 0 ||
        /[\u0000-\u001f\u007f]/u.test(reason))) ||
    (outcome === "failed" ||
      outcome === "not_started" ||
      outcome === "superseded") !==
      (reason === null)
  )
    fail(path, "invalid permission review summary");
  // Whole milliseconds, as the Host counts them.
  const durationMs = nullableWireId(item.durationMs, `${path}.durationMs`);
  let usage: NonNullable<UiRecord["review"]>["usage"] = null;
  if (item.usage !== null) {
    const used = object(item.usage, `${path}.usage`, [
      "input",
      "output",
      "cacheRead",
      "cacheCreation",
    ]);
    usage = {
      input: wireId(used.input, `${path}.usage.input`),
      output: wireId(used.output, `${path}.usage.output`),
      cacheRead: wireId(used.cacheRead, `${path}.usage.cacheRead`),
      cacheCreation: wireId(used.cacheCreation, `${path}.usage.cacheCreation`),
    };
  }
  // A request never reviewed spent nothing; a superseded review ended
  // before any reply counted, and names no cause of its own.
  if (
    (outcome === "not_started" && (durationMs !== null || usage !== null)) ||
    (outcome === "superseded" && (cause !== null || usage !== null)) ||
    (durationMs !== null &&
      usage === null &&
      (outcome === "allow_once" ||
        outcome === "deny" ||
        outcome === "needs_user"))
  )
    fail(path, "invalid permission review spending");
  return { outcome, cause, reason, durationMs, usage };
}
function decodeUiRecord(value: unknown, path: string): UiRecord {
  const hasAnchor = Object.hasOwn(record(value, path), "afterOutputCount");
  const item = object(value, path, [
    ...(hasAnchor ? ["afterOutputCount"] : []),
    ...(Object.hasOwn(record(value, path), "reviewAuthority")
      ? ["reviewAuthority"]
      : []),
    "requestId",
    "runId",
    "order",
    "kind",
    "state",
    "agentRequestId",
    "permission",
    "detail",
    "itemCount",
    "detailTruncated",
    "redacted",
    "answeredBy",
    "policyBasis",
    "reviewReason",
    "review",
  ]);
  const kind = enumValue(item.kind, `${path}.kind`, uiRecordKinds);
  const agentRequestId = stringValue(
    item.agentRequestId,
    `${path}.agentRequestId`,
  );
  const permission =
    item.permission === null
      ? null
      : decodePermissionHistory(item.permission, `${path}.permission`);
  if (permission !== null && permission.requestId !== agentRequestId)
    fail(`${path}.permission`, "permission request identity must match record");
  const state = enumValue(item.state, `${path}.state`, uiRecordStates);
  const answeredBy = nullableEnum(item.answeredBy, `${path}.answeredBy`, [
    "user",
    "reviewer",
    "policy",
  ] as const);
  const policyBasis = nullableEnum(item.policyBasis, `${path}.policyBasis`, [
    "grant",
    "hard_limit",
    "user_named_host",
  ] as const);
  // A policy answer always says why MetaWork's rules answered, and nothing
  // else names a basis. A hard limit only denies; a host the user wrote
  // only allows; a remembered choice does either.
  if (
    (answeredBy === "policy") !== (policyBasis !== null) ||
    (policyBasis === "hard_limit" && state !== "denied") ||
    (policyBasis === "user_named_host" && state !== "allowed_once")
  )
    fail(
      path,
      "a policy answer names its basis, and only a policy answer does",
    );
  let reviewAuthority: UiRecord["reviewAuthority"];
  if ("reviewAuthority" in item) {
    const authority = object(item.reviewAuthority, path + ".reviewAuthority", [
      "approvalRevision",
      "policyGeneration",
    ]);
    reviewAuthority = {
      approvalRevision: positiveWireId(
        authority.approvalRevision,
        path + ".reviewAuthority.approvalRevision",
      ),
      policyGeneration: positiveWireId(
        authority.policyGeneration,
        path + ".reviewAuthority.policyGeneration",
      ),
    };
    if (
      answeredBy !== "reviewer" ||
      (permission &&
        permission.policyGeneration !== reviewAuthority.policyGeneration)
    )
      fail(
        path,
        "review authority must match the reviewer and request generation",
      );
  }
  const reviewReason =
    item.reviewReason === null
      ? null
      : nonEmptyString(item.reviewReason, `${path}.reviewReason`);
  if (
    // Nobody answers a cancelled request, nor one an unattended run's wait
    // ended unanswered, nor one an inserted message dropped; every other
    // record has its answerer.
    (state === "cancelled" ||
      state === "unanswered" ||
      state === "skipped_for_input") !==
      (answeredBy === null) ||
    (answeredBy === "reviewer") !== (reviewReason !== null) ||
    ((answeredBy === "reviewer" || answeredBy === "policy") &&
      state !== "allowed_once" &&
      state !== "denied") ||
    (reviewReason !== null &&
      (new TextEncoder().encode(reviewReason).length > 512 ||
        reviewReason.trim().length === 0 ||
        /[\u0000-\u001f\u007f]/u.test(reviewReason)))
  )
    fail(path, "invalid permission review audit");
  const review = decodePermissionReview(item.review, `${path}.review`);
  if (
    answeredBy === "reviewer" &&
    review !== null &&
    (review.outcome !== (state === "denied" ? "deny" : "allow_once") ||
      review.reason !== reviewReason)
  )
    fail(path, "review summary must match reviewer decision");
  // Something other than the reviewer ended the request first: a person's
  // answer, or nobody's (a stop, a close, an unattended request released).
  if (
    review?.outcome === "superseded" &&
    answeredBy !== null &&
    answeredBy !== "user"
  )
    fail(path, "a superseded review belongs to a person's answer or nobody's");
  return {
    review,
    ...(hasAnchor
      ? {
          afterOutputCount: processAnchor(
            item.afterOutputCount,
            path + ".afterOutputCount",
          ),
        }
      : {}),
    requestId: positiveWireId(item.requestId, `${path}.requestId`),
    runId: positiveWireId(item.runId, `${path}.runId`),
    order: positiveWireId(item.order, `${path}.order`),
    kind,
    state,
    answeredBy,
    policyBasis,
    ...(reviewAuthority ? { reviewAuthority } : {}),
    reviewReason,
    agentRequestId,
    permission,
    detail: stringValue(item.detail, `${path}.detail`),
    itemCount: nonNegativeNumber(item.itemCount, `${path}.itemCount`),
    detailTruncated: booleanValue(
      item.detailTruncated,
      `${path}.detailTruncated`,
    ),
    redacted: booleanValue(item.redacted, `${path}.redacted`),
  };
}
function decodePermissionPresentation(
  value: unknown,
  path: string,
  namespace: unknown,
  tool: unknown,
): PendingUi["presentation"] {
  if (value === null) return null;
  if ((value as JsonObject)?.kind === "scheduled_tasks")
    return decodeScheduledTasksPermissionPresentation(
      value,
      path,
      namespace,
      tool,
    );
  if ((value as JsonObject)?.kind === "separate_task")
    return decodeSeparateTaskPermissionPresentation(
      value,
      path,
      namespace,
      tool,
    );
  const kind = enumValue((value as JsonObject)?.kind, `${path}.kind`, [
    "command",
    "read",
    "write",
    "edit",
    "web_fetch",
  ] as const);
  const tools = {
    command: "Bash",
    read: "Read",
    write: "Write",
    edit: "Edit",
    web_fetch: "WebFetch",
  };
  if (namespace !== "builtin" || tool !== tools[kind])
    fail(path, "presentation must match the built-in request identity");
  const item = object(
    value,
    path,
    kind === "command"
      ? ["kind", "command", "description"]
      : ["kind", "target"],
  );
  if (kind === "command")
    return {
      kind,
      command: stringValue(item.command, `${path}.command`),
      description:
        item.description === null
          ? null
          : stringValue(item.description, `${path}.description`),
    };
  return { kind, target: stringValue(item.target, `${path}.target`) };
}

function decodePendingUi(value: unknown, path: string): PendingUi | null {
  if (value === null) return null;
  if (typeof value !== "object" || Array.isArray(value))
    fail(path, "expected request object or null");
  const kind = stringValue((value as JsonObject).kind, `${path}.kind`);
  if (kind === "permission") {
    const item = object(value, path, [
      "requestId",
      "runId",
      "order",
      "redacted",
      "kind",
      "toolNamespace",
      "tool",
      "toolBinding",
      "args",
      "presentation",
      "availableChoices",
      ...(Object.hasOwn(value, "previousPolicy") ? ["previousPolicy"] : []),
      "policyGeneration",
      "canonicalArgumentsDigest",
      "candidate",
      "remember",
      "onceOnly",
      "reason",
      "unattendedDeadlineUnixMs",
    ]);
    const availableChoices = arrayValue(
      item.availableChoices,
      `${path}.availableChoices`,
      (choice, choicePath) => enumValue(choice, choicePath, permissionChoices),
    );
    const rememberedAllow = availableChoices.includes("allow_session");
    if (
      "previousPolicy" in item &&
      (item.previousPolicy !== true || rememberedAllow)
    )
      fail(
        path,
        "a request from the previous policy only accepts one-time choices",
      );
    if (availableChoices.length === 0)
      fail(
        `${path}.availableChoices`,
        "permission request must expose a choice",
      );
    if (new Set(availableChoices).size !== availableChoices.length)
      fail(`${path}.availableChoices`, "permission choices must be unique");
    const candidate =
      item.candidate === null
        ? null
        : (() => {
            const scope = enumValue(
              (item.candidate as JsonObject)?.scope,
              `${path}.candidate.scope`,
              ["exact_arguments", "file_target"] as const,
            );
            const candidateItem = object(
              item.candidate,
              `${path}.candidate`,
              scope === "file_target"
                ? ["ruleId", "scope", "target"]
                : ["ruleId", "scope"],
            );
            const ruleId = nonEmptyString(
              candidateItem.ruleId,
              `${path}.candidate.ruleId`,
            );
            if (scope === "file_target") {
              if (
                item.toolNamespace !== "builtin" ||
                (item.tool !== "Write" && item.tool !== "Edit")
              )
                fail(
                  `${path}.candidate.scope`,
                  "file_target requires built-in Write or Edit",
                );
              return {
                ruleId,
                scope,
                target: nonEmptyString(
                  candidateItem.target,
                  `${path}.candidate.target`,
                ),
              };
            }
            return { ruleId, scope };
          })();
    const remember = decodePermissionRemember(
      item.remember,
      `${path}.remember`,
      item.toolNamespace,
      item.tool,
    );
    if (candidate === null && remember === null && rememberedAllow)
      fail(
        `${path}.availableChoices`,
        "Session choices require a permission candidate",
      );
    if (remember !== null && !rememberedAllow)
      fail(
        `${path}.availableChoices`,
        "a remembered scope offers the Session choice",
      );
    const onceOnly =
      item.onceOnly === null
        ? null
        : enumValue(item.onceOnly, `${path}.onceOnly`, permissionOnceOnly);
    if (
      onceOnly !== null &&
      (rememberedAllow ||
        remember !== null ||
        "previousPolicy" in item ||
        !availableChoices.includes("allow_once"))
    )
      fail(
        `${path}.onceOnly`,
        "only a card that allows once and offers nothing to remember says why",
      );
    if (
      onceOnly === "runs_code" &&
      (item.toolNamespace !== "builtin" || item.tool !== "Bash")
    )
      fail(`${path}.onceOnly`, "runs_code belongs to built-in Bash");
    const reason = decodePermissionReason(item.reason, `${path}.reason`);
    return {
      presentation: decodePermissionPresentation(
        item.presentation,
        `${path}.presentation`,
        item.toolNamespace,
        item.tool,
      ),
      requestId: positiveWireId(item.requestId, `${path}.requestId`),
      runId: positiveWireId(item.runId, `${path}.runId`),
      order: positiveWireId(item.order, `${path}.order`),
      redacted: booleanValue(item.redacted, `${path}.redacted`),
      kind,
      toolNamespace: enumValue(item.toolNamespace, `${path}.toolNamespace`, [
        "builtin",
        "host",
        "mcp",
      ] as const),
      tool: stringValue(item.tool, `${path}.tool`),
      toolBinding: nonEmptyString(item.toolBinding, `${path}.toolBinding`),
      args: stringValue(item.args, `${path}.args`),
      availableChoices,
      ...(item.previousPolicy === true
        ? { previousPolicy: true as const }
        : {}),
      policyGeneration: positiveWireId(
        item.policyGeneration,
        `${path}.policyGeneration`,
      ),
      canonicalArgumentsDigest: nonEmptyString(
        item.canonicalArgumentsDigest,
        `${path}.canonicalArgumentsDigest`,
      ),
      candidate,
      remember,
      onceOnly,
      reason,
      unattendedDeadlineUnixMs:
        item.unattendedDeadlineUnixMs === null
          ? null
          : positiveWireId(
              item.unattendedDeadlineUnixMs,
              `${path}.unattendedDeadlineUnixMs`,
            ),
    };
  }
  return fail(`${path}.kind`, "unexpected request kind");
}
const sensitivePlaces = [
  "ssh",
  "gnupg",
  "aws",
  "azure",
  "gcloud",
  "kube",
  "docker",
  "gh",
  "git_credentials",
  "netrc",
  "package_tokens",
  "ai_tools",
  "browser_profiles",
  "os_credentials",
  "metawork_data",
] as const;
const readAccessTools = {
  read: { builtin: ["Read"], host: ["ViewImage", "ReadOffice"] },
  list: { builtin: ["Glob"], host: [] },
  search: { builtin: ["Grep"], host: [] },
} as const;
function decodePermissionRemember(
  value: unknown,
  path: string,
  toolNamespace: unknown,
  tool: unknown,
): PendingUi["remember"] {
  if (value === null) return null;
  const kind = enumValue((value as JsonObject)?.kind, `${path}.kind`, [
    "sensitive_read",
    "domain",
  ] as const);
  if (kind === "domain") {
    const item = object(value, path, ["kind", "host"]);
    if (toolNamespace !== "builtin" || tool !== "WebFetch")
      fail(path, "a host is remembered for WebFetch only");
    const host = nonEmptyString(item.host, `${path}.host`);
    if (!/^(?:[a-z0-9_-]+(?:\.[a-z0-9_-]+)*|\[[0-9a-f:.]+\])$/u.test(host))
      fail(`${path}.host`, "expected a normalized host");
    return { kind, host };
  }
  const item = object(value, path, ["kind", "place", "access", "target"]);
  const access = enumValue(item.access, `${path}.access`, [
    "read",
    "list",
    "search",
  ] as const);
  const tools: readonly string[] =
    toolNamespace === "builtin" || toolNamespace === "host"
      ? readAccessTools[access][toolNamespace]
      : [];
  if (typeof tool !== "string" || !tools.includes(tool))
    fail(path, "a location is remembered for the read that asked only");
  return {
    kind,
    place: enumValue(item.place, `${path}.place`, sensitivePlaces),
    access,
    target:
      item.target === null
        ? null
        : nonEmptyString(item.target, `${path}.target`),
  };
}
function decodePermissionReason(
  value: unknown,
  path: string,
): PendingUi["reason"] {
  if (value === null) return null;
  const kind = enumValue((value as JsonObject)?.kind, `${path}.kind`, [
    "sensitive_location",
    "sensitive_command",
    "unverifiable_path",
    "unverifiable_url",
  ] as const);
  if (kind === "sensitive_location" || kind === "sensitive_command") {
    const item = object(value, path, ["kind", "place"]);
    return {
      kind,
      place: enumValue(item.place, `${path}.place`, sensitivePlaces),
    };
  }
  object(value, path, ["kind"]);
  return { kind };
}
function decodeTaskMcpAuthority(
  value: unknown,
  path: string,
): TaskMcpAuthority {
  const item = object(value, path, ["kind", "selection"]);
  const kind = enumValue(item.kind, `${path}.kind`, [
    "ready",
    "unavailable",
  ] as const);
  if (kind === "ready") {
    return {
      kind,
      selection: enumValue(item.selection, `${path}.selection`, [
        "selected",
        "none",
      ] as const),
    };
  }
  if (item.selection !== null)
    fail(`${path}.selection`, "unavailable authority cannot have a selection");
  return { kind, selection: null };
}
function decodeTaskApprovalChange(
  value: unknown,
  path: string,
): TaskApprovalChange {
  const item = object(value, path, ["revision", "targetMode", "state"]);
  return {
    revision: positiveWireId(item.revision, `${path}.revision`),
    targetMode: enumValue(item.targetMode, `${path}.targetMode`, approvalModes),
    state: enumValue(item.state, `${path}.state`, [
      "pending",
      "recovering",
      "outcome_unknown",
    ] as const),
  };
}
function decodeTaskApprovalResult(
  value: unknown,
  path: string,
): TaskApprovalResult {
  const item = decodeTaskApprovalResultWire(value, path);
  const { revision, outcome, reason } = item;
  if (outcome === "completed" || outcome === "verifying") {
    if (reason !== null) fail(`${path}.reason`, "expected null");
    return { revision, outcome, reason: null };
  }
  if (reason === null) fail(`${path}.reason`, "expected failure reason");
  return { revision, outcome, reason };
}
function inputOperationId(value: unknown, path: string): string {
  const id = stringValue(value, path);
  if (!/^[!-~]{1,64}$/.test(id))
    fail(path, "expected bounded printable operation identity");
  return id;
}
const turnStartReasons = [
  "access_denied",
  "not_regular_file",
  "outside_workspace",
  "not_utf8",
  "invalid_path",
  "io_error",
] as const;
function decodeTurnStart(value: unknown, path: string): TurnStartView | null {
  if (value === null) return null;
  const item = object(value, path, [
    "state",
    "operationId",
    "revision",
    "projectUnreadable",
    "referencesUnresolved",
    "previousUnreturned",
    "projectReason",
    "globalReason",
    "skillSkipped",
  ]);
  const state = enumValue(item.state, `${path}.state`, [
    "reading",
    "question",
    "returned",
    "notice",
  ] as const);
  const operationId =
    item.operationId === null
      ? null
      : inputOperationId(item.operationId, `${path}.operationId`);
  if ((state === "question" || state === "returned") && operationId === null)
    fail(path, "turn-start message identity missing");
  return {
    state,
    operationId,
    revision: positiveWireId(item.revision, `${path}.revision`),
    projectUnreadable: booleanValue(
      item.projectUnreadable,
      `${path}.projectUnreadable`,
    ),
    referencesUnresolved: booleanValue(
      item.referencesUnresolved,
      `${path}.referencesUnresolved`,
    ),
    previousUnreturned: booleanValue(
      item.previousUnreturned,
      `${path}.previousUnreturned`,
    ),
    projectReason:
      item.projectReason === null
        ? null
        : enumValue(
            item.projectReason,
            `${path}.projectReason`,
            turnStartReasons,
          ),
    globalReason:
      item.globalReason === null
        ? null
        : enumValue(
            item.globalReason,
            `${path}.globalReason`,
            turnStartReasons,
          ),
    skillSkipped: booleanValue(item.skillSkipped, `${path}.skillSkipped`),
  };
}
function countValue(value: unknown, path: string) {
  const count = numberValue(value, path);
  if (count < 0) fail(path, "expected non-negative safe integer");
  return count;
}
function decodeTaskSharing(value: unknown, path: string): TaskSharing {
  const tooLarge = record(value, path).state === "too_large";
  const item = object(value, path, [
    ...(tooLarge ? ["canKeep"] : []),
    "state",
    "product",
    "pid",
    "reason",
    "sinceMs",
    "wakeups",
    "previousExecution",
    "checking",
    "loading",
    "loadFailed",
    "newerFormat",
    "root",
    "takeover",
    "refusal",
    "notice",
    "fromCopy",
    "wakeupsEnded",
    "messageReturned",
    "editReturned",
    "loaded",
    "controls",
    "content",
    "folder",
  ]);
  const controls = object(item.controls, `${path}.controls`, [
    "send",
    "takeOver",
    "rename",
    "archive",
    "delete",
    "change",
    "copy",
  ]);
  const flag = (name: string) =>
    booleanValue(controls[name], `${path}.controls.${name}`);
  const content =
    item.content === null
      ? null
      : object(item.content, `${path}.content`, [
          "version",
          "total",
          "begins",
          "rewritten",
          "compactBoundary",
          "writer",
          "afterRunId",
        ]);
  const takeover = enumValue(
    item.takeover,
    `${path}.takeover`,
    sharedTakeovers,
  );
  const refusal = nullableEnum(item.refusal, `${path}.refusal`, sharedRefusals);
  if ((takeover === "refused") !== (refusal !== null))
    fail(path, "inconsistent takeover");
  return {
    ...(tooLarge
      ? { canKeep: booleanValue(item.canKeep, `${path}.canKeep`) }
      : {}),
    state: enumValue(item.state, `${path}.state`, sharedStates),
    product: enumValue(item.product, `${path}.product`, sharedProducts),
    pid: item.pid === null ? null : countValue(item.pid, `${path}.pid`),
    reason: nullableEnum(item.reason, `${path}.reason`, sharedBusyReasons),
    sinceMs:
      item.sinceMs === null
        ? null
        : countValue(item.sinceMs, `${path}.sinceMs`),
    wakeups: countValue(item.wakeups, `${path}.wakeups`),
    previousExecution: booleanValue(
      item.previousExecution,
      `${path}.previousExecution`,
    ),
    checking: booleanValue(item.checking, `${path}.checking`),
    loading: booleanValue(item.loading, `${path}.loading`),
    loadFailed: booleanValue(item.loadFailed, `${path}.loadFailed`),
    newerFormat: booleanValue(item.newerFormat, `${path}.newerFormat`),
    root: nullableEnum(item.root, `${path}.root`, sharedRootProblems),
    takeover,
    refusal,
    notice: enumValue(item.notice, `${path}.notice`, sharedNotices),
    fromCopy: booleanValue(item.fromCopy, `${path}.fromCopy`),
    wakeupsEnded: countValue(item.wakeupsEnded, `${path}.wakeupsEnded`),
    messageReturned: booleanValue(
      item.messageReturned,
      `${path}.messageReturned`,
    ),
    editReturned: booleanValue(item.editReturned, `${path}.editReturned`),
    loaded: countValue(item.loaded, `${path}.loaded`),
    controls: {
      send: flag("send"),
      takeOver: controls.takeOver === null ? null : flag("takeOver"),
      rename: flag("rename"),
      archive: flag("archive"),
      delete: flag("delete"),
      change: flag("change"),
      copy: flag("copy"),
    },
    content:
      content === null
        ? null
        : {
            version: countValue(content.version, `${path}.content.version`),
            total: countValue(content.total, `${path}.content.total`),
            begins: countValue(content.begins, `${path}.content.begins`),
            rewritten: booleanValue(
              content.rewritten,
              `${path}.content.rewritten`,
            ),
            compactBoundary: countValue(
              content.compactBoundary,
              `${path}.content.compactBoundary`,
            ),
            writer: enumValue(
              content.writer,
              `${path}.content.writer`,
              sharedProducts,
            ),
            afterRunId:
              content.afterRunId === null
                ? null
                : String(
                    countValue(
                      content.afterRunId,
                      `${path}.content.afterRunId`,
                    ),
                  ),
          },
    folder:
      item.folder === null ? null : stringValue(item.folder, `${path}.folder`),
  };
}
function decodeSharedSegments(value: unknown, path: string): SharedSegments {
  const item = object(value, path, ["state", "version", "omitted", "items"]);
  let previous = -1;
  const items = arrayValue(
    item.items,
    `${path}.items`,
    (entry, entryPath): SharedSegment => {
      const segment = object(entry, entryPath, [
        "first",
        "last",
        "kind",
        "afterRunId",
      ]);
      const first = countValue(segment.first, `${entryPath}.first`);
      const last = countValue(segment.last, `${entryPath}.last`);
      if (first <= previous || last < first)
        fail(entryPath, "shared segments out of order");
      previous = last;
      return {
        first,
        last,
        kind: enumValue(segment.kind, `${entryPath}.kind`, sharedSegmentKinds),
        afterRunId:
          segment.afterRunId === null
            ? null
            : positiveWireId(segment.afterRunId, `${entryPath}.afterRunId`),
      };
    },
  );
  if (items.length === 0) fail(path, "shared segments must not be empty");
  return {
    state: enumValue(item.state, `${path}.state`, sharedSegmentStates),
    version:
      item.version === null
        ? null
        : countValue(item.version, `${path}.version`),
    omitted: countValue(item.omitted, `${path}.omitted`),
    items,
  };
}
function decodeTaskSharingRow(value: unknown, path: string): TaskSharingRow {
  const item = object(value, path, ["state", "product"]);
  return {
    state: nullableEnum(item.state, `${path}.state`, sharedStates),
    product: enumValue(item.product, `${path}.product`, sharedProducts),
  };
}
function decodeTaskGoal(value: unknown, path: string): TaskGoalView {
  const item = object(value, path, [
    "objective",
    "state",
    "pausing",
    "reason",
    "elapsedMs",
    "resumable",
  ]);
  const state = enumValue(item.state, `${path}.state`, goalStates);
  const reason =
    item.reason === null ? null : stringValue(item.reason, `${path}.reason`);
  if ((reason !== null) !== (state === "ask" || state === "blocked"))
    fail(`${path}.reason`, "a goal says why where it asks or cannot go on");
  return {
    objective: stringValue(item.objective, `${path}.objective`),
    state,
    pausing: booleanValue(item.pausing, `${path}.pausing`),
    reason,
    elapsedMs: wireId(item.elapsedMs, `${path}.elapsedMs`),
    resumable: booleanValue(item.resumable, `${path}.resumable`),
  };
}
function decodeTask(
  value: unknown,
  path: string,
  manifest: RunManifest[],
  runs: RunView[],
): TaskView {
  const item = object(value, path, [
    ...(Object.hasOwn(record(value, path), "sharing") ? ["sharing"] : []),
    ...["sharingEnded", "sharingOutgrown", "savedHereOnly"].filter((name) =>
      Object.hasOwn(record(value, path), name),
    ),
    ...(Object.hasOwn(record(value, path), "sharedSegments")
      ? ["sharedSegments"]
      : []),
    ...(Object.hasOwn(record(value, path), "conversationOutputs")
      ? ["conversationOutputs"]
      : []),
    ...(Object.hasOwn(record(value, path), "sessionCloseRetryAvailable")
      ? ["sessionCloseRetryAvailable"]
      : []),
    ...(Object.hasOwn(record(value, path), "goal") ? ["goal"] : []),
    ...(Object.hasOwn(record(value, path), "modelInputBlocker")
      ? ["modelInputBlocker"]
      : []),
    "inputReady",
    "signal",
    "compactBlocker",
    ...(Object.hasOwn(record(value, path), "checkpointLimitAtRun")
      ? ["checkpointLimitAtRun"]
      : []),
    "inputAcceptance",
    "inputSubmissions",
    "id",
    "recentOrder",
    "title",
    "workspaceId",
    "projectId",
    "permissionProfile",
    "approvalMode",
    "approvalRevision",
    "availableApprovalModes",
    "approvalChange",
    "approvalResult",
    "permissionReviewState",
    "permissionReviewExplanation",
    "permissionReviewStartedAtUnixMs",
    "binding",
    "modelIntent",
    "reasoningEffort",
    "modelSelectionAvailability",
    "mcpAuthority",
    "skillCatalog",
    "lifecycle",
    "deletionStatus",
    "continuationAvailable",
    "continuationUnavailableReason",
    "continuationRecoveryAvailable",
    "archived",
    "unreadCompletionRunId",
    "restorePermission",
    "activeOperation",
    "currentRunId",
    "currentRunPhase",
    "context",
    "runs",
    "compacts",
    "pendingUi",
    "uiHistory",
  ]);
  const bindingItem = object(item.binding, `${path}.binding`, [
    "epoch",
    "availability",
    "protocol",
    "model",
    "executionGeneration",
    "unavailableReason",
  ]);
  const availability = enumValue(
    bindingItem.availability,
    `${path}.binding.availability`,
    bindingAvailabilities,
  );
  const unavailableReason = nullableEnum(
    bindingItem.unavailableReason,
    `${path}.binding.unavailableReason`,
    ["runtime_detached"] as const,
  );
  if ((availability === "available") !== (unavailableReason === null))
    fail(
      `${path}.binding`,
      "availability and unavailable reason must describe the same binding state",
    );
  const binding = {
    epoch: positiveWireId(bindingItem.epoch, `${path}.binding.epoch`),
    availability,
    protocol: enumValue(
      bindingItem.protocol,
      `${path}.binding.protocol`,
      protocols,
    ),
    model: stringValue(bindingItem.model, `${path}.binding.model`),
    executionGeneration: positiveWireId(
      bindingItem.executionGeneration,
      `${path}.binding.executionGeneration`,
    ),
    unavailableReason,
  };
  const modelIntent =
    item.modelIntent === null
      ? null
      : (() => {
          const intent = object(item.modelIntent, `${path}.modelIntent`, [
            "modelRef",
            "selectionRevision",
            "state",
          ]);
          const selectionRevision = positiveU64WireId(
            intent.selectionRevision,
            `${path}.modelIntent.selectionRevision`,
          );
          return {
            modelRef: decodeRequiredModelRef(
              intent.modelRef,
              `${path}.modelIntent.modelRef`,
            ),
            selectionRevision,
            state: enumValue(intent.state, `${path}.modelIntent.state`, [
              "committed",
              "outcome_unknown",
            ] as const),
          };
        })();
  const reasoningEffort = nullableEnum(
    item.reasoningEffort,
    `${path}.reasoningEffort`,
    reasoningEfforts,
  ) as ReasoningEffort | null;
  const modelSelectionAvailability = enumValue(
    item.modelSelectionAvailability,
    `${path}.modelSelectionAvailability`,
    [
      "available",
      "catalog_loading",
      "catalog_unavailable",
      "task_unavailable",
    ] as const,
  );
  const mcpAuthority =
    item.mcpAuthority === null
      ? null
      : decodeTaskMcpAuthority(item.mcpAuthority, `${path}.mcpAuthority`);
  for (const run of runs) {
    for (const input of run.additionalInputs) {
      if (
        input.transferredToRunId !== null &&
        BigInt(input.transferredToRunId) <= BigInt(run.id)
      )
        // An edited message may have replaced that Run: then no page has it.
        fail(path, "input transfer must target a later Run");
      if (
        (input.state === "continuing" || input.state === "transferred") &&
        run.terminal?.outcome !== "completed"
      )
        fail(
          path,
          "only a normally completed Run can await input continuation",
        );
    }
  }
  const permissionProfile = enumValue(
    item.permissionProfile,
    `${path}.permissionProfile`,
    permissionProfiles,
  );
  const approvalMode = enumValue(
    item.approvalMode,
    `${path}.approvalMode`,
    approvalModes,
  );
  const approvalRevision = positiveWireId(
    item.approvalRevision,
    `${path}.approvalRevision`,
  );
  const availableApprovalModes = arrayValue(
    item.availableApprovalModes,
    `${path}.availableApprovalModes`,
    (mode, modePath) => enumValue(mode, modePath, approvalModes),
  );
  if (new Set(availableApprovalModes).size !== availableApprovalModes.length)
    fail(`${path}.availableApprovalModes`, "duplicate approval mode");
  const approvalChange =
    item.approvalChange === null
      ? null
      : decodeTaskApprovalChange(item.approvalChange, `${path}.approvalChange`);
  const approvalResult =
    item.approvalResult === null
      ? null
      : decodeTaskApprovalResult(item.approvalResult, `${path}.approvalResult`);
  if (
    approvalChange &&
    (availableApprovalModes.length !== 0 || approvalResult !== null)
  )
    fail(
      path,
      "pending approval change cannot admit another intent or publish a result",
    );
  if (
    approvalChange &&
    BigInt(approvalChange.revision) !== BigInt(approvalRevision) &&
    BigInt(approvalChange.revision) !== BigInt(approvalRevision) + 1n
  )
    fail(path, "approval intent must reference the current or next revision");
  if (
    (approvalResult?.outcome === "completed" ||
      approvalResult?.outcome === "verifying") &&
    approvalResult.revision !== approvalRevision
  )
    fail(path, "completed approval result must match the committed revision");
  const permissionReviewState = enumValue(
    item.permissionReviewState,
    `${path}.permissionReviewState`,
    ["idle", "reviewing", "needs_user"] as const,
  );
  let permissionReviewExplanation: TaskView["permissionReviewExplanation"] =
    null;
  if (item.permissionReviewExplanation !== null) {
    const explanationPath = `${path}.permissionReviewExplanation`;
    const explanation = object(
      item.permissionReviewExplanation,
      explanationPath,
      ["cause", "reason"],
    );
    const cause = enumValue(explanation.cause, `${explanationPath}.cause`, [
      "unavailable",
      "reviewer_concern",
      "rejection_limit",
      "context_incomplete",
      "timeout",
      "call_failed",
      "invalid_response",
      "capacity",
      "input_changed",
      "state_changed",
      "sensitive_location",
      "unverifiable_target",
    ] as const);
    const reason =
      explanation.reason === null
        ? null
        : nonEmptyString(explanation.reason, `${explanationPath}.reason`);
    if (
      permissionReviewState !== "needs_user" ||
      (reason !== null &&
        ((cause !== "reviewer_concern" && cause !== "rejection_limit") ||
          new TextEncoder().encode(reason).length > 512 ||
          reason.trim().length === 0 ||
          /[\u0000-\u001f\u007f]/u.test(reason)))
    )
      fail(
        explanationPath,
        "expected a bounded explanation for the current manual handoff",
      );
    permissionReviewExplanation = { cause, reason };
  }
  const permissionReviewStartedAtUnixMs =
    item.permissionReviewStartedAtUnixMs === null
      ? null
      : positiveWireId(
          item.permissionReviewStartedAtUnixMs,
          `${path}.permissionReviewStartedAtUnixMs`,
        );
  if (
    permissionReviewStartedAtUnixMs !== null &&
    permissionReviewState !== "reviewing"
  )
    fail(
      `${path}.permissionReviewStartedAtUnixMs`,
      "expected a start only for a review under way",
    );
  if (
    (approvalMode === "full_access") !==
      (permissionProfile === "full_access") ||
    (approvalMode !== "auto_review" && permissionReviewState !== "idle")
  )
    fail(path, "approval mode must match session execution facts");
  const context = decodeConversationContext(item.context, `${path}.context`);
  const compacts = arrayValue(item.compacts, `${path}.compacts`, decodeCompact);
  const lifecycle = enumValue(
    item.lifecycle,
    `${path}.lifecycle`,
    taskLifecycles,
  );
  const deletionStatus = enumValue(
    item.deletionStatus,
    `${path}.deletionStatus`,
    ["idle", "deleting", "failed"] as const,
  );
  const continuationAvailable = booleanValue(
    item.continuationAvailable,
    `${path}.continuationAvailable`,
  );
  const continuationUnavailableReason = nullableEnum(
    item.continuationUnavailableReason,
    `${path}.continuationUnavailableReason`,
    [
      "session_poisoned",
      "closing",
      "task_archived",
      "session_recovery_required",
      "session_recovery_in_progress",
      "session_recovery_failed",
      "persistence_unavailable",
      "checkpoint_unavailable",
      "execution_rebind_required",
      "workspace_unavailable",
      "authority_unavailable",
      "runtime_unavailable",
      "history_read_only",
      "conversation_lost",
    ] as const,
  );
  if (continuationAvailable !== (continuationUnavailableReason === null))
    fail(path, "continuation availability and unavailable reason must agree");
  const archived = booleanValue(item.archived, `${path}.archived`);
  const unreadCompletionRunId =
    item.unreadCompletionRunId === null
      ? null
      : positiveWireId(
          item.unreadCompletionRunId,
          `${path}.unreadCompletionRunId`,
        );
  if (unreadCompletionRunId !== null) {
    let latestTerminal: RunManifest | null = null;
    for (const run of manifest) {
      if (
        run.terminal !== null &&
        (latestTerminal === null || BigInt(run.id) > BigInt(latestTerminal.id))
      )
        latestTerminal = run;
    }
    if (
      archived ||
      latestTerminal?.id !== unreadCompletionRunId ||
      latestTerminal.terminal?.outcome !== "completed"
    )
      fail(
        `${path}.unreadCompletionRunId`,
        "unread completion must reference the latest terminal completed Run",
      );
  }
  if (deletionStatus === "deleting" && lifecycle !== "closing")
    fail(path, "an in-progress deletion must have closing lifecycle");
  const restorePermission =
    item.restorePermission === null
      ? null
      : (() => {
          const summary = object(
            item.restorePermission,
            `${path}.restorePermission`,
            ["restoredRules", "invalidatedRules"],
          );
          return {
            restoredRules: wireId(
              summary.restoredRules,
              `${path}.restorePermission.restoredRules`,
            ),
            invalidatedRules: wireId(
              summary.invalidatedRules,
              `${path}.restorePermission.invalidatedRules`,
            ),
          };
        })();
  const continuationRecoveryAvailable = booleanValue(
    item.continuationRecoveryAvailable,
    `${path}.continuationRecoveryAvailable`,
  );
  const currentRunId = wireId(item.currentRunId, `${path}.currentRunId`);
  const currentRunPhase = nullableEnum(
    item.currentRunPhase,
    `${path}.currentRunPhase`,
    nonTerminalRunPhases,
  );
  const activeOperation =
    item.activeOperation === null
      ? null
      : (() => {
          const operation = object(
            item.activeOperation,
            `${path}.activeOperation`,
            ["kind", "id"],
          );
          return {
            kind: enumValue(operation.kind, `${path}.activeOperation.kind`, [
              "run",
              "compact",
              "restore",
            ] as const),
            id: positiveWireId(operation.id, `${path}.activeOperation.id`),
          };
        })();
  if ((currentRunId === "0") !== (currentRunPhase === null))
    fail(path, "current Run identity and phase must both be present or absent");
  if (currentRunPhase !== null) {
    const current = manifest.find((run) => run.id === currentRunId);
    if (!current || current.phase !== currentRunPhase)
      fail(path, "current Run must reference a matching projected Run");
    if (archived) fail(path, "an archived Task cannot have a current Run");
  }
  const activeRuns = manifest.filter((run) =>
    nonTerminalRunPhases.includes(run.phase as never),
  );
  if (
    (currentRunPhase === null && activeRuns.length !== 0) ||
    (currentRunPhase !== null &&
      (activeRuns.length !== 1 || activeRuns[0]!.id !== currentRunId))
  )
    fail(path, "current Run must be the only non-terminal projected Run");
  const pendingUi = decodePendingUi(item.pendingUi, `${path}.pendingUi`);
  if (
    pendingUi &&
    (currentRunPhase !== "waiting_ui" || pendingUi.runId !== currentRunId)
  )
    fail(path, "pending UI must belong to the current waiting Run");
  const uiHistory = arrayValue(
    item.uiHistory,
    `${path}.uiHistory`,
    decodeUiRecord,
  );
  const acceptance = object(item.inputAcceptance, `${path}.inputAcceptance`, [
    "available",
    "reason",
  ]);
  const inputAcceptance = {
    available: booleanValue(
      acceptance.available,
      `${path}.inputAcceptance.available`,
    ),
    reason:
      acceptance.reason === null
        ? null
        : enumValue(
            acceptance.reason,
            `${path}.inputAcceptance.reason`,
            sendInputReasons,
          ),
  };
  if (inputAcceptance.available !== (inputAcceptance.reason === null))
    fail(path, "inconsistent input acceptance");
  const inputSubmissions = arrayValue(
    item.inputSubmissions,
    `${path}.inputSubmissions`,
    (raw, p): WaitingInputView => {
      const entry = object(raw, p, [
        "submission",
        "input",
        "state",
        "reason",
        "queue",
        ...(Object.hasOwn(record(raw, p), "inputSize") ? ["inputSize"] : []),
        ...(record(raw, p).reason === "session_close_failed"
          ? ["blockingTaskId"]
          : []),
        ...(Object.hasOwn(record(raw, p), "retryAvailable")
          ? ["retryAvailable"]
          : []),
      ]);
      const state = enumValue(entry.state, `${p}.state`, [
        "waiting",
        "failed",
        "cancelled",
        "interrupted",
      ] as const);
      const reason =
        entry.reason === null
          ? null
          : enumValue(entry.reason, `${p}.reason`, sendInputReasons);
      if ((state === "waiting" || state === "interrupted") && reason !== null)
        fail(p, "waiting or restored input has no failure reason");
      if (reason === "session_close_failed" && state !== "failed")
        fail(p, "Session blocker requires failed input");
      // A message that failed, or one the user stopped, before it started
      // may keep a copy for one explicit resend.
      if (
        Object.hasOwn(entry, "retryAvailable") &&
        (entry.retryAvailable !== true ||
          (state !== "failed" && state !== "cancelled"))
      )
        fail(p, "Retry requires a failed or stopped input");
      return {
        ...decodeSessionBlocker(entry, reason, p),
        ...decodeInputSize(
          entry,
          p,
          state === "failed" && reason === "combined_input_too_large",
        ),
        ...(entry.retryAvailable === true
          ? { retryAvailable: true as const }
          : {}),
        submission: decodeInputSubmission(entry.submission, `${p}.submission`),
        input: decodeSentInput(entry.input, `${p}.input`),
        state,
        reason,
        queue: decodeWaitingInputQueue(entry.queue, `${p}.queue`, state),
      };
    },
  );
  if (inputSubmissions.length > 64) fail(path, "too many input submissions");
  const runIds = new Set(manifest.map((run) => run.id));
  if (context.pressure !== null && !runIds.has(context.pressure.sourceRunId))
    fail(path, "Conversation context must reference projected Run history");
  if (binding.availability !== "available" && context.pressure !== null)
    fail(path, "detached Task cannot expose Conversation context observations");
  const compactIds = new Set(compacts.map((compact) => compact.operationId));
  if (compactIds.size !== compacts.length)
    fail(path, "Compact operation identities must be unique");
  for (const compact of compacts) {
    const afterRun = manifest.find((run) => run.id === compact.afterRunId);
    if (!afterRun || nonTerminalRunPhases.includes(afterRun.phase as never))
      fail(path, "Compact history must follow a terminal projected Run");
  }
  const activeCompacts = compacts.filter((compact) =>
    nonTerminalCompactPhases.includes(compact.phase as never),
  );
  if (activeCompacts.length > 1)
    fail(path, "a Task cannot have multiple active Compact operations");
  if (activeOperation?.kind === "run") {
    if (activeOperation.id !== currentRunId || currentRunPhase === null)
      fail(path, "active Run operation must match the current Run");
    if (activeCompacts.length !== 0)
      fail(path, "Run and Compact cannot be active together");
  } else if (activeOperation?.kind === "compact") {
    if (archived) fail(path, "an archived Task cannot have an active Compact");
    if (
      activeCompacts.length !== 1 ||
      activeCompacts[0]!.operationId !== activeOperation.id ||
      currentRunPhase !== null
    )
      fail(path, "active Compact operation must be the only active Task work");
  } else if (activeOperation?.kind === "restore") {
    if (archived || lifecycle !== "open")
      fail(path, "only an open visible Task can restore its conversation");
    if (currentRunPhase !== null || activeCompacts.length !== 0)
      fail(path, "active recovery must be the only active Task work");
    if (continuationUnavailableReason !== "session_recovery_in_progress")
      fail(path, "active recovery must project recovery in progress");
  } else if (currentRunPhase !== null || activeCompacts.length !== 0) {
    fail(path, "active Task work must have an active operation identity");
  }
  const requestIds = new Set<string>();
  // Tool records are paged, so their orders are not here. The Host checks
  // Tool, File Change and approval orders against each other when it saves
  // and loads history; this page still checks the orders it carries.
  const activityOrders = new Map(
    manifest.map((run) => [run.id, new Set<string>()]),
  );
  for (const record of uiHistory) {
    if (!runIds.has(record.runId))
      fail(path, "UI history must reference a projected Run");
    const owner = manifest.find((run) => run.id === record.runId)!;
    if (record.answeredBy === "reviewer") {
      // Checked against the delegation it answered under, or for an older
      // record, the approval profile its Run was created with.
      if (
        record.reviewAuthority
          ? BigInt(record.reviewAuthority.approvalRevision) >
            BigInt(approvalRevision)
          : owner.permissionProfile !== "approval_required"
      )
        fail(path, "reviewer decisions require a delegated approval session");
      // A scheduled occurrence's Run is reviewed too, but nobody may be
      // watching it: a step the reviewer would refuse goes to a person.
      if (
        owner.permissionInteraction === "noninteractive" &&
        record.state !== "allowed_once"
      )
        fail(path, "an unattended Run's reviewer only allows once");
    }
    if (requestIds.has(record.requestId))
      fail(path, "UI history request identities must be unique");
    requestIds.add(record.requestId);
    const orders = activityOrders.get(record.runId)!;
    if (orders.has(record.order))
      fail(path, "activity order must be unique within a Run");
    orders.add(record.order);
  }
  if (pendingUi && requestIds.has(pendingUi.requestId))
    fail(path, "a pending UI request cannot already be resolved");
  if (pendingUi && lifecycle !== "open")
    fail(path, "a non-open Task cannot expose actionable UI");
  if (pendingUi) {
    const orders = activityOrders.get(pendingUi.runId)!;
    if (orders.has(pendingUi.order))
      fail(path, "activity order must be unique within a Run");
  }
  if (
    !continuationAvailable &&
    lifecycle === "open" &&
    (currentRunPhase !== null || pendingUi !== null)
  )
    fail(path, "an open non-continuable Task cannot have active work");
  if (lifecycle !== "open" && continuationAvailable)
    fail(path, "a non-open Task cannot accept future work");
  if (continuationAvailable && binding.availability !== "available")
    fail(path, "a Task without an available binding cannot accept future work");
  if (
    continuationUnavailableReason === "session_recovery_in_progress" &&
    activeOperation?.kind !== "restore"
  )
    fail(path, "recovery in progress requires an active recovery operation");
  if (continuationRecoveryAvailable) {
    if (
      lifecycle !== "open" ||
      archived ||
      activeOperation !== null ||
      continuationAvailable ||
      (continuationUnavailableReason !== "session_recovery_required" &&
        continuationUnavailableReason !== "session_recovery_failed")
    )
      fail(
        path,
        "recovery availability must describe an eligible detached Task",
      );
  }
  if (continuationAvailable && continuationRecoveryAvailable)
    fail(path, "continuation and recovery cannot both be available");
  if (
    Object.hasOwn(item, "sessionCloseRetryAvailable") &&
    item.sessionCloseRetryAvailable !== true
  )
    fail(path, "invalid Session close retry availability");
  for (const name of ["sharingEnded", "sharingOutgrown", "savedHereOnly"])
    if (Object.hasOwn(item, name) && item[name] !== true)
      fail(`${path}.${name}`, "expected true");
  return {
    ...(Object.hasOwn(item, "sharingEnded") ? { sharingEnded: true } : {}),
    ...(Object.hasOwn(item, "sharingOutgrown")
      ? { sharingOutgrown: true }
      : {}),
    ...(Object.hasOwn(item, "savedHereOnly") ? { savedHereOnly: true } : {}),
    ...(Object.hasOwn(item, "sharing")
      ? { sharing: decodeTaskSharing(item.sharing, `${path}.sharing`) }
      : {}),
    ...(Object.hasOwn(item, "sharedSegments")
      ? {
          sharedSegments: decodeSharedSegments(
            item.sharedSegments,
            `${path}.sharedSegments`,
          ),
        }
      : {}),
    inputReady: booleanValue(item.inputReady, `${path}.inputReady`),
    ...(item.sessionCloseRetryAvailable === true
      ? { sessionCloseRetryAvailable: true as const }
      : {}),
    ...(Object.hasOwn(item, "goal")
      ? { goal: decodeTaskGoal(item.goal, `${path}.goal`) }
      : {}),
    ...(Object.hasOwn(item, "modelInputBlocker")
      ? {
          modelInputBlocker: enumValue(
            item.modelInputBlocker,
            `${path}.modelInputBlocker`,
            modelInputBlockers,
          ),
        }
      : {}),
    inputAcceptance,
    inputSubmissions,
    id: positiveWireId(item.id, `${path}.id`),
    recentOrder: positiveWireId(item.recentOrder, `${path}.recentOrder`),
    title: stringValue(item.title, `${path}.title`),
    projectId:
      item.projectId === null
        ? null
        : positiveWireId(item.projectId, `${path}.projectId`),
    workspaceId: positiveWireId(item.workspaceId, `${path}.workspaceId`),
    signal: nullableEnum(item.signal, `${path}.signal`, taskNavigationSignals),
    ...(Object.hasOwn(item, "checkpointLimitAtRun")
      ? {
          checkpointLimitAtRun:
            item.checkpointLimitAtRun === null
              ? null
              : decimalString(
                  item.checkpointLimitAtRun,
                  path + ".checkpointLimitAtRun",
                ),
        }
      : {}),
    compactBlocker: nullableEnum(
      item.compactBlocker,
      `${path}.compactBlocker`,
      taskActionBlockers,
    ),
    permissionProfile,
    approvalMode,
    approvalRevision,
    availableApprovalModes,
    approvalChange,
    approvalResult,
    permissionReviewState,
    permissionReviewExplanation,
    permissionReviewStartedAtUnixMs,
    binding,
    modelIntent,
    reasoningEffort,
    modelSelectionAvailability,
    mcpAuthority,
    skillCatalog: decodeSkillCatalog(item.skillCatalog, `${path}.skillCatalog`),
    lifecycle,
    deletionStatus,
    continuationAvailable,
    continuationUnavailableReason,
    continuationRecoveryAvailable,
    archived,
    unreadCompletionRunId,
    restorePermission,
    activeOperation,
    currentRunId,
    currentRunPhase,
    context,
    runs,
    ...(item.conversationOutputs === undefined
      ? {}
      : {
          conversationOutputs: decodeConversationOutputs(
            item.conversationOutputs,
            `${path}.conversationOutputs`,
            manifest,
          ),
        }),
    compacts,
    pendingUi,
    uiHistory,
  };
}
function decodeWorkspace(value: unknown, path: string): WorkspaceView {
  const item = object(value, path, [
    "id",
    "epoch",
    "kind",
    "projectEntry",
    "projectPinned",
    "displayName",
    "canonicalRoot",
    "redacted",
    "authorization",
    "lastRemovalFailure",
    "recentOrder",
    "signals",
  ]);
  const signals = object(item.signals, `${path}.signals`, [
    "running",
    "attention",
    "failedOrInterrupted",
  ]);
  const kind = enumValue(item.kind, `${path}.kind`, workspaceKinds);
  const projectEntry = booleanValue(item.projectEntry, `${path}.projectEntry`);
  const projectPinned = booleanValue(
    item.projectPinned,
    `${path}.projectPinned`,
  );
  if (projectPinned && !projectEntry)
    fail(`${path}.projectPinned`, "only a project entry can be pinned");
  const authorization = enumValue(
    item.authorization,
    `${path}.authorization`,
    workspaceAuthorizations,
  );
  const lastRemovalFailure = nullableEnum(
    item.lastRemovalFailure,
    `${path}.lastRemovalFailure`,
    ["task_close_failed"] as const,
  );
  const recentOrder = wireId(item.recentOrder, `${path}.recentOrder`);
  if (kind === "manual" && recentOrder === "0")
    fail(`${path}.recentOrder`, "manual Workspace requires recent order");
  if (
    kind === "automatic" &&
    (projectEntry ||
      recentOrder !== "0" ||
      authorization !== "available" ||
      lastRemovalFailure !== null)
  )
    fail(
      path,
      "automatic Workspace must remain Task-owned without project source settings",
    );
  return {
    id: positiveWireId(item.id, `${path}.id`),
    epoch: positiveWireId(item.epoch, `${path}.epoch`),
    kind,
    projectEntry,
    projectPinned,
    displayName: stringValue(item.displayName, `${path}.displayName`),
    canonicalRoot: stringValue(item.canonicalRoot, `${path}.canonicalRoot`),
    redacted: booleanValue(item.redacted, `${path}.redacted`),
    authorization,
    lastRemovalFailure,
    recentOrder,
    signals: {
      running: nonNegativeNumber(signals.running, `${path}.signals.running`),
      attention: nonNegativeNumber(
        signals.attention,
        `${path}.signals.attention`,
      ),
      failedOrInterrupted: nonNegativeNumber(
        signals.failedOrInterrupted,
        `${path}.signals.failedOrInterrupted`,
      ),
    },
  };
}
function scheduleTimezone(value: unknown, path: string) {
  const timezone = stringValue(value, path);
  if (!/^[A-Za-z0-9_+./-]{1,128}$/.test(timezone))
    fail(path, "expected IANA timezone");
  return timezone;
}

function scheduleLocalTime(value: unknown, path: string) {
  const time = stringValue(value, path);
  if (!/^(?:[01]\d|2[0-3]):[0-5]\d$/.test(time)) fail(path, "expected HH:mm");
  return time;
}

function decodeScheduledTask(value: unknown, path: string): ScheduledTaskView {
  const item = object(value, path, [
    "id",
    "epoch",
    "title",
    "titleRedacted",
    "approvalMode",
    "enabled",
    "health",
    "failureReason",
    "admission",
    "binding",
    "input",
    "recurrence",
    "nextRunAtUnixSeconds",
    "occurrences",
  ]);
  const bindingRoot = object(item.binding, `${path}.binding`, [
    "status",
    "modelRef",
    "sourceGeneration",
    "protocol",
    "reasoningEffort",
  ]);
  const bindingStatus = enumValue(
    bindingRoot.status,
    `${path}.binding.status`,
    ["bound"] as const,
  );
  const binding = {
    status: bindingStatus,
    modelRef: decodeRequiredModelRef(
      bindingRoot.modelRef,
      `${path}.binding.modelRef`,
    ),
    sourceGeneration: positiveWireId(
      bindingRoot.sourceGeneration,
      `${path}.binding.sourceGeneration`,
    ),
    protocol: enumValue(
      bindingRoot.protocol,
      `${path}.binding.protocol`,
      protocols,
    ),
    reasoningEffort: nullableEnum(
      bindingRoot.reasoningEffort,
      `${path}.binding.reasoningEffort`,
      reasoningEfforts,
    ) as ReasoningEffort | null,
  };
  if (
    typeof item.input !== "object" ||
    item.input === null ||
    Array.isArray(item.input)
  )
    fail(`${path}.input`, "expected object");
  const inputObject = item.input as JsonObject;
  const inputKind = stringValue(inputObject.kind, `${path}.input.kind`);
  if (inputKind !== "text")
    fail(`${path}.input.kind`, "unexpected scheduled Task input kind");
  const text = object(item.input, `${path}.input`, [
    "kind",
    "text",
    "redacted",
  ]);
  const input = {
    kind: "text" as const,
    text: stringValue(text.text, `${path}.input.text`),
    redacted: booleanValue(text.redacted, `${path}.input.redacted`),
  };
  if (
    typeof item.recurrence !== "object" ||
    item.recurrence === null ||
    Array.isArray(item.recurrence)
  )
    fail(`${path}.recurrence`, "expected object");
  const recurrenceObject = item.recurrence as JsonObject;
  const recurrenceKind = stringValue(
    recurrenceObject.kind,
    `${path}.recurrence.kind`,
  );
  const recurrence =
    recurrenceKind === "once"
      ? (() => {
          const once = object(item.recurrence, `${path}.recurrence`, [
            "kind",
            "atUnixSeconds",
          ]);
          return {
            kind: "once" as const,
            atUnixSeconds: positiveWireId(
              once.atUnixSeconds,
              `${path}.recurrence.atUnixSeconds`,
            ),
          };
        })()
      : recurrenceKind === "interval"
        ? (() => {
            const interval = object(item.recurrence, `${path}.recurrence`, [
              "kind",
              "startAtUnixSeconds",
              "everySeconds",
            ]);
            return {
              kind: "interval" as const,
              startAtUnixSeconds: positiveWireId(
                interval.startAtUnixSeconds,
                `${path}.recurrence.startAtUnixSeconds`,
              ),
              everySeconds: positiveWireId(
                interval.everySeconds,
                `${path}.recurrence.everySeconds`,
              ),
            };
          })()
        : recurrenceKind === "calendar"
          ? (() => {
              const rule = object(item.recurrence, `${path}.recurrence`, [
                "kind",
                "startAtUnixSeconds",
                "timezone",
                "frequency",
                "localTime",
                ...(Object.hasOwn(
                  record(item.recurrence, `${path}.recurrence`),
                  "days",
                )
                  ? ["days"]
                  : []),
              ]);
              const timezone = scheduleTimezone(
                rule.timezone,
                `${path}.recurrence.timezone`,
              );
              const localTime = scheduleLocalTime(
                rule.localTime,
                `${path}.recurrence.localTime`,
              );
              const start = positiveWireId(
                rule.startAtUnixSeconds,
                `${path}.recurrence.startAtUnixSeconds`,
              );
              if (BigInt(start) > 253402300799n)
                fail(
                  `${path}.recurrence.startAtUnixSeconds`,
                  "out of calendar range",
                );
              const frequency = enumValue(
                rule.frequency,
                `${path}.recurrence.frequency`,
                ["hourly", "daily", "weekly", "monthly", "yearly"] as const,
              );
              let days: number[] | undefined;
              if (rule.days !== undefined) {
                const limit =
                  frequency === "weekly" ? 7 : frequency === "monthly" ? 31 : 0;
                const values = arrayValue(
                  rule.days,
                  `${path}.recurrence.days`,
                  (value) => value,
                );
                if (!limit || !values.length || values.length > limit)
                  fail(`${path}.recurrence.days`, "invalid calendar days");
                let previous = 0;
                days = values.map((value, index) => {
                  if (
                    typeof value !== "number" ||
                    !Number.isInteger(value) ||
                    value <= previous ||
                    value > limit
                  )
                    fail(
                      `${path}.recurrence.days[${index}]`,
                      "expected ordered unique calendar day",
                    );
                  previous = value as number;
                  return value as number;
                });
              }
              return {
                kind: "calendar" as const,
                startAtUnixSeconds: start,
                timezone,
                localTime,
                frequency,
                ...(days ? { days } : {}),
              };
            })()
          : fail(`${path}.recurrence.kind`, "unexpected recurrence kind");
  const occurrences = arrayValue(
    item.occurrences,
    `${path}.occurrences`,
    (value, occurrencePath) => {
      const last = object(value, occurrencePath, [
        "plannedAtUnixSeconds",
        "triggeredAtUnixSeconds",
        "source",
        "result",
        "taskId",
        "reason",
        "taskOutcome",
        "taskCause",
        "unapprovedSteps",
        "awaitingApproval",
      ]);
      const result = enumValue(last.result, `${occurrencePath}.result`, [
        "claimed",
        "submitted",
        "skipped",
        "rejected",
      ] as const);
      const taskId =
        last.taskId === null
          ? null
          : positiveWireId(last.taskId, `${occurrencePath}.taskId`);
      const reason = nullableEnum(
        last.reason,
        `${occurrencePath}.reason`,
        scheduledTaskFailureReasons,
      );
      const taskOutcome = nullableEnum(
        last.taskOutcome,
        `${occurrencePath}.taskOutcome`,
        [
          "completed",
          "stopped",
          "cancelled",
          "interrupted",
          "failed",
          "dependency_contract_failure",
          "unavailable",
        ] as const,
      );
      if (
        result === "claimed" &&
        (taskId !== null || reason !== null || taskOutcome !== null)
      )
        fail(occurrencePath, "claimed occurrence cannot expose terminal facts");
      if (
        result === "submitted" &&
        (taskId === null ||
          (reason !== null &&
            (reason !== "permission_required" || taskOutcome === null)))
      )
        fail(
          occurrencePath,
          "submitted occurrence requires a Task and only permits a terminal permission reason",
        );
      if (
        result === "skipped" &&
        ((taskId !== null && reason !== "previous_task_running") ||
          reason === null ||
          taskOutcome !== null)
      )
        fail(
          occurrencePath,
          "skipped occurrence permits a blocker Task only for previous_task_running",
        );
      if (result === "rejected" && (reason === null || taskOutcome !== null))
        fail(
          occurrencePath,
          "rejected occurrence requires a reason and may reference a Task",
        );
      const taskCause = nullableEnum(
        last.taskCause,
        `${occurrencePath}.taskCause`,
        runCauses,
      );
      if (
        taskCause !== null &&
        (taskOutcome === null || taskOutcome === "unavailable")
      )
        fail(occurrencePath, "a Task cause requires the Task's outcome");
      const unapprovedSteps = booleanValue(
        last.unapprovedSteps,
        `${occurrencePath}.unapprovedSteps`,
      );
      const awaitingApproval = booleanValue(
        last.awaitingApproval,
        `${occurrencePath}.awaitingApproval`,
      );
      if (
        unapprovedSteps &&
        (taskOutcome === null || taskOutcome === "unavailable")
      )
        fail(occurrencePath, "unapproved steps require the Task's outcome");
      if (awaitingApproval && (result !== "submitted" || taskOutcome !== null))
        fail(occurrencePath, "only a running Task can await an approval");
      return {
        plannedAtUnixSeconds: positiveWireId(
          last.plannedAtUnixSeconds,
          `${occurrencePath}.plannedAtUnixSeconds`,
        ),
        triggeredAtUnixSeconds: positiveWireId(
          last.triggeredAtUnixSeconds,
          `${occurrencePath}.triggeredAtUnixSeconds`,
        ),
        source: enumValue(last.source, `${occurrencePath}.source`, [
          "timer",
          "manual",
        ] as const),
        result,
        taskId,
        reason,
        taskOutcome,
        taskCause,
        unapprovedSteps,
        awaitingApproval,
      };
    },
  );
  const health = enumValue(item.health, `${path}.health`, scheduledTaskHealth);
  const failureReason = nullableEnum(
    item.failureReason,
    `${path}.failureReason`,
    scheduledTaskFailureReasons,
  );
  const enabled = booleanValue(item.enabled, `${path}.enabled`);
  const nextRunAtUnixSeconds =
    item.nextRunAtUnixSeconds === null
      ? null
      : positiveWireId(
          item.nextRunAtUnixSeconds,
          `${path}.nextRunAtUnixSeconds`,
        );
  if (enabled !== (health === "ready" && nextRunAtUnixSeconds !== null))
    fail(path, "enabled schedule must be ready and expose its next run");
  if ((health === "needs_attention") !== (failureReason !== null))
    fail(path, "Schedule attention and failure reason must agree");
  return {
    id: positiveWireId(item.id, `${path}.id`),
    epoch: positiveWireId(item.epoch, `${path}.epoch`),
    title: stringValue(item.title, `${path}.title`),
    titleRedacted: booleanValue(item.titleRedacted, `${path}.titleRedacted`),
    approvalMode: enumValue(
      item.approvalMode,
      `${path}.approvalMode`,
      approvalModes,
    ),
    enabled,
    health,
    failureReason,
    admission: enumValue(
      item.admission,
      `${path}.admission`,
      scheduledTaskAdmissions,
    ),
    binding,
    input,
    recurrence,
    nextRunAtUnixSeconds,
    occurrences,
  };
}
function decodeMcpManagement(value: unknown, path: string): McpManagementView {
  const item = object(value, path, [
    "availability",
    "managementHealth",
    "operation",
    "configurationApply",
    "authorizationOperation",
    "desiredGeneration",
    "runtimeAlignment",
    "redacted",
    "servers",
    "retainedMemberCount",
    "applyFailureCount",
    "runtimeUncertain",
    "runtimeTimeoutLimitMs",
    "closeWarning",
  ]);
  const count = (value: unknown, path: string) => {
    const result = nonNegativeNumber(value, path);
    if (!Number.isSafeInteger(result))
      fail(path, "expected nonnegative safe integer");
    return result;
  };
  const retainedMemberCount = count(
    item.retainedMemberCount,
    `${path}.retainedMemberCount`,
  );
  const applyFailureCount = count(
    item.applyFailureCount,
    `${path}.applyFailureCount`,
  );
  const runtimeTimeoutLimitMs = count(
    item.runtimeTimeoutLimitMs,
    `${path}.runtimeTimeoutLimitMs`,
  );
  if (runtimeTimeoutLimitMs === 0 || runtimeTimeoutLimitMs > 0xffffffff)
    fail(
      `${path}.runtimeTimeoutLimitMs`,
      "expected positive u32 timeout limit",
    );
  const runtimeUncertain = booleanValue(
    item.runtimeUncertain,
    `${path}.runtimeUncertain`,
  );
  const closeWarning =
    item.closeWarning === null
      ? null
      : (() => {
          const warning = object(item.closeWarning, `${path}.closeWarning`, [
            "serverId",
            "serial",
          ]);
          return {
            serverId: stringValue(
              warning.serverId,
              `${path}.closeWarning.serverId`,
            ),
            serial: decimalString(
              warning.serial,
              `${path}.closeWarning.serial`,
            ),
          };
        })();
  const availability = enumValue(
    item.availability,
    `${path}.availability`,
    mcpAvailabilities,
  );
  const managementHealth = enumValue(
    item.managementHealth,
    `${path}.managementHealth`,
    mcpManagementHealthValues,
  );
  const operation = enumValue(item.operation, `${path}.operation`, [
    "idle",
    "saving",
    "refreshing",
  ] as const);
  const configurationApply = enumValue(
    item.configurationApply,
    `${path}.configurationApply`,
    mcpConfigurationApplyValues,
  );
  const authorizationItem = record(
    item.authorizationOperation,
    `${path}.authorizationOperation`,
  );
  const authorizationKind = enumValue(
    authorizationItem.kind,
    `${path}.authorizationOperation.kind`,
    ["idle", ...mcpAuthorizationPhaseValues] as const,
  );
  const authorizationOperation =
    authorizationKind === "idle"
      ? (() => {
          exactKeys(authorizationItem, `${path}.authorizationOperation`, [
            "kind",
          ]);
          return { kind: "idle" as const };
        })()
      : (() => {
          exactKeys(authorizationItem, `${path}.authorizationOperation`, [
            "kind",
            "serverId",
            "operationId",
          ]);
          return {
            kind: authorizationKind,
            serverId: nonEmptyString(
              authorizationItem.serverId,
              `${path}.authorizationOperation.serverId`,
            ),
            operationId: nonEmptyString(
              authorizationItem.operationId,
              `${path}.authorizationOperation.operationId`,
            ),
          };
        })();
  const desiredGeneration =
    item.desiredGeneration === null
      ? null
      : wireId(item.desiredGeneration, `${path}.desiredGeneration`);
  const runtimeAlignment = enumValue(
    item.runtimeAlignment,
    `${path}.runtimeAlignment`,
    mcpRuntimeAlignmentValues,
  );
  const servers = arrayValue(
    item.servers,
    `${path}.servers`,
    (value, serverPath) => {
      const server = object(value, serverPath, [
        "id",
        "displayName",
        "namespace",
        "transport",
        "authMode",
        "negotiation",
        "timeoutMs",
        "connection",
        "approvalStatus",
        "authorizationStatus",
        "canAuthorize",
        "desiredEnabled",
        "runtimeStatus",
        "connectionRecovery",
        "newTaskAccess",
        "diagnostic",
        "connectionTest",
        "authorizationFailure",
        "tools",
        "taskReferenceCount",
        "applyStatus",
      ]);
      const tools = arrayValue(
        server.tools,
        `${serverPath}.tools`,
        (value, toolPath) => {
          const tool = object(value, toolPath, [
            "name",
            "discovered",
            "desiredAllowed",
            "availableToNewTasks",
          ]);
          const decoded = {
            name: nonEmptyString(tool.name, `${toolPath}.name`),
            discovered: booleanValue(tool.discovered, `${toolPath}.discovered`),
            desiredAllowed: booleanValue(
              tool.desiredAllowed,
              `${toolPath}.desiredAllowed`,
            ),
            availableToNewTasks: booleanValue(
              tool.availableToNewTasks,
              `${toolPath}.availableToNewTasks`,
            ),
          };
          if (
            decoded.availableToNewTasks &&
            (!decoded.discovered || !decoded.desiredAllowed)
          )
            fail(
              toolPath,
              "new-task authority requires discovered allowed tool",
            );
          return decoded;
        },
      );
      if (new Set(tools.map((tool) => tool.name)).size !== tools.length)
        fail(
          `${serverPath}.tools`,
          "MCP tool names must be unique within a server",
        );
      const transport = enumValue(server.transport, `${serverPath}.transport`, [
        "stdio",
        "streamable_http",
      ] as const);
      const decodeSlots = (slotValue: unknown, slotPath: string) => {
        const slots = arrayValue(slotValue, slotPath, (value, itemPath) => {
          const slot = object(value, itemPath, ["name", "status"]);
          return {
            name: nonEmptyString(slot.name, `${itemPath}.name`),
            status: enumValue(slot.status, `${itemPath}.status`, [
              "missing",
              "set",
            ] as const),
          };
        });
        if (
          new Set(slots.map((slot) => slot.name.toLowerCase())).size !==
          slots.length
        )
          fail(slotPath, "MCP secret slot names must be unique");
        return slots;
      };
      const connection =
        server.connection === null
          ? null
          : (() => {
              const item = record(
                server.connection,
                `${serverPath}.connection`,
              );
              const kind = enumValue(
                item.kind,
                `${serverPath}.connection.kind`,
                ["stdio", "streamable_http"] as const,
              );
              if (kind !== transport)
                fail(serverPath, "MCP transport and connection disagree");
              if (kind === "stdio") {
                exactKeys(item, `${serverPath}.connection`, [
                  "kind",
                  "command",
                  "arguments",
                  "cwd",
                  "environment",
                ]);
                return {
                  kind: "stdio" as const,
                  command: nonEmptyString(
                    item.command,
                    `${serverPath}.connection.command`,
                  ),
                  arguments: arrayValue(
                    item.arguments,
                    `${serverPath}.connection.arguments`,
                    (value, path) => stringValue(value, path),
                  ),
                  cwd:
                    item.cwd === null
                      ? null
                      : nonEmptyString(
                          item.cwd,
                          `${serverPath}.connection.cwd`,
                        ),
                  environment: decodeSlots(
                    item.environment,
                    `${serverPath}.connection.environment`,
                  ),
                };
              }
              exactKeys(item, `${serverPath}.connection`, [
                "kind",
                "endpoint",
                ...(item.sensitiveEndpoint === undefined
                  ? []
                  : ["sensitiveEndpoint"]),
                "headers",
                "registrationKind",
                "clientId",
                "tokenEndpointAuthMethod",
                "clientSecretStatus",
              ]);
              return {
                kind: "streamable_http" as const,
                endpoint: nonEmptyString(
                  item.endpoint,
                  `${serverPath}.connection.endpoint`,
                ),
                ...(item.sensitiveEndpoint === undefined
                  ? {}
                  : {
                      sensitiveEndpoint: booleanValue(
                        item.sensitiveEndpoint,
                        `${serverPath}.connection.sensitiveEndpoint`,
                      ),
                    }),
                headers: decodeSlots(
                  item.headers,
                  `${serverPath}.connection.headers`,
                ),
                registrationKind: enumValue(
                  item.registrationKind,
                  `${serverPath}.connection.registrationKind`,
                  ["none", "automatic", "pre_registered"] as const,
                ),
                clientId:
                  item.clientId === null
                    ? null
                    : nonEmptyString(
                        item.clientId,
                        `${serverPath}.connection.clientId`,
                      ),
                tokenEndpointAuthMethod:
                  item.tokenEndpointAuthMethod === null
                    ? null
                    : enumValue(
                        item.tokenEndpointAuthMethod,
                        `${serverPath}.connection.tokenEndpointAuthMethod`,
                        [
                          "none",
                          "client_secret_basic",
                          "client_secret_post",
                        ] as const,
                      ),
                clientSecretStatus: enumValue(
                  item.clientSecretStatus,
                  `${serverPath}.connection.clientSecretStatus`,
                  ["not_required", "missing", "set"] as const,
                ),
              };
            })();
      const connectionTestItem = object(
        server.connectionTest,
        `${serverPath}.connectionTest`,
        ["status", "toolCount", "issueCount", "diagnostic", "httpStatus"],
      );
      const connectionTestStatus = enumValue(
        connectionTestItem.status,
        `${serverPath}.connectionTest.status`,
        ["untested", "testing", "connected", "failed", "unavailable"] as const,
      );
      const connectionTestDiagnostic = nullableEnum(
        connectionTestItem.diagnostic,
        `${serverPath}.connectionTest.diagnostic`,
        mcpDiagnosticValues,
      );
      // A failed test always names its cause; no other result has one.
      if (
        (connectionTestDiagnostic !== null) !==
        (connectionTestStatus === "failed")
      )
        fail(
          `${serverPath}.connectionTest.diagnostic`,
          "expected a reason code exactly for a failed test",
        );
      const connectionTestHttpStatus =
        connectionTestItem.httpStatus === null
          ? null
          : numberValue(
              connectionTestItem.httpStatus,
              `${serverPath}.connectionTest.httpStatus`,
            );
      if (
        connectionTestHttpStatus !== null &&
        (connectionTestStatus !== "failed" ||
          !Number.isInteger(connectionTestHttpStatus) ||
          connectionTestHttpStatus < 100 ||
          connectionTestHttpStatus > 599)
      )
        fail(
          `${serverPath}.connectionTest.httpStatus`,
          "expected the HTTP status of a failed test",
        );
      const connectionTest = {
        status: connectionTestStatus,
        toolCount: nonNegativeNumber(
          connectionTestItem.toolCount,
          `${serverPath}.connectionTest.toolCount`,
        ),
        issueCount: nonNegativeNumber(
          connectionTestItem.issueCount,
          `${serverPath}.connectionTest.issueCount`,
        ),
        diagnostic: connectionTestDiagnostic,
        httpStatus: connectionTestHttpStatus,
      };
      const authMode = enumValue(server.authMode, `${serverPath}.authMode`, [
        "none",
        "static",
        "oauth",
      ] as const);
      if (connection !== null && connection.kind === "streamable_http") {
        if ((authMode === "oauth") !== (connection.registrationKind !== "none"))
          fail(serverPath, "OAuth registration must match auth mode");
        if (
          connection.registrationKind === "pre_registered" &&
          (connection.clientId === null ||
            connection.tokenEndpointAuthMethod === null)
        )
          fail(
            serverPath,
            "pre-registered OAuth client must expose its public configuration",
          );
        if (
          authMode !== "oauth" &&
          (connection.registrationKind !== "none" ||
            connection.clientId !== null ||
            connection.tokenEndpointAuthMethod !== null ||
            connection.clientSecretStatus !== "not_required")
        )
          fail(serverPath, "non-OAuth server cannot expose OAuth client state");
        if (
          connection.tokenEndpointAuthMethod === "none" &&
          connection.clientSecretStatus !== "not_required"
        )
          fail(serverPath, "public OAuth client cannot expose a client secret");
        if (
          (connection.tokenEndpointAuthMethod === "client_secret_basic" ||
            connection.tokenEndpointAuthMethod === "client_secret_post") &&
          connection.clientSecretStatus === "not_required"
        )
          fail(serverPath, "confidential OAuth client requires a secret state");
      }
      if (
        connection !== null &&
        connection.kind === "stdio" &&
        authMode === "oauth"
      )
        fail(serverPath, "STDIO cannot use OAuth");
      return {
        id: nonEmptyString(server.id, `${serverPath}.id`),
        displayName: nonEmptyString(
          server.displayName,
          `${serverPath}.displayName`,
        ),
        namespace: nonEmptyString(server.namespace, `${serverPath}.namespace`),
        transport,
        authMode,
        negotiation: enumValue(
          server.negotiation,
          `${serverPath}.negotiation`,
          ["automatic", "modern_only", "compat_only"] as const,
        ),
        timeoutMs: positiveNumber(server.timeoutMs, `${serverPath}.timeoutMs`),
        connection,
        approvalStatus: enumValue(
          server.approvalStatus,
          `${serverPath}.approvalStatus`,
          ["unapproved", "approved"] as const,
        ),
        authorizationStatus: enumValue(
          server.authorizationStatus,
          `${serverPath}.authorizationStatus`,
          mcpAuthorizationStatusValues,
        ),
        canAuthorize: booleanValue(
          server.canAuthorize,
          `${serverPath}.canAuthorize`,
        ),
        taskReferenceCount: count(
          server.taskReferenceCount,
          `${serverPath}.taskReferenceCount`,
        ),
        applyStatus: enumValue(
          server.applyStatus,
          `${serverPath}.applyStatus`,
          mcpApplyStatusValues,
        ),
        desiredEnabled: booleanValue(
          server.desiredEnabled,
          `${serverPath}.desiredEnabled`,
        ),
        runtimeStatus: enumValue(
          server.runtimeStatus,
          `${serverPath}.runtimeStatus`,
          mcpRuntimeStatusValues,
        ),
        connectionRecovery: nullableEnum(
          server.connectionRecovery,
          `${serverPath}.connectionRecovery`,
          mcpConnectionRecoveryValues,
        ),
        newTaskAccess: enumValue(
          server.newTaskAccess,
          `${serverPath}.newTaskAccess`,
          mcpNewTaskAccessValues,
        ),
        diagnostic: nullableEnum(
          server.diagnostic,
          `${serverPath}.diagnostic`,
          mcpDiagnosticValues,
        ),
        connectionTest,
        authorizationFailure: decodeMcpAuthorizationFailure(
          server.authorizationFailure,
          `${serverPath}.authorizationFailure`,
        ),
        tools,
      };
    },
  );
  if (new Set(servers.map((server) => server.id)).size !== servers.length)
    fail(`${path}.servers`, "MCP server identities must be unique");
  if (
    new Set(servers.map((server) => server.namespace)).size !== servers.length
  )
    fail(`${path}.servers`, "MCP server namespaces must be unique");
  if (
    desiredGeneration === null &&
    (runtimeAlignment !== "unknown" ||
      servers.length !== 0 ||
      configurationApply !== "idle" ||
      authorizationOperation.kind !== "idle")
  )
    fail(path, "unknown desired state must hide alignment and servers");
  if (
    managementHealth === "outcome_unknown" &&
    (desiredGeneration !== null ||
      runtimeAlignment !== "unknown" ||
      servers.length !== 0 ||
      configurationApply !== "idle" ||
      authorizationOperation.kind !== "idle")
  )
    fail(path, "outcome-unknown management cannot claim desired state");
  if (managementHealth === "ready" && desiredGeneration === null)
    fail(path, "ready management requires a canonical desired generation");
  if (
    authorizationOperation.kind !== "idle" &&
    !servers.some((server) => server.id === authorizationOperation.serverId)
  )
    fail(path, "MCP authorization operation must bind a published server");
  if (
    availability === "ready" &&
    servers.some((server) =>
      [
        "needs_authentication",
        "unreachable",
        "invalid_catalog",
        "disconnected",
      ].includes(server.runtimeStatus),
    )
  )
    fail(path, "ready MCP Runtime cannot contain attention states");
  if (
    servers.some(
      (server) =>
        (server.runtimeStatus === "disconnected") !==
        (server.connectionRecovery !== null),
    )
  )
    fail(path, "only a disconnected server reports its reconnection");
  if (
    servers.filter(
      (server) => !server.desiredEnabled && server.taskReferenceCount > 0,
    ).length > retainedMemberCount
  )
    fail(path, "retained members must include referenced disabled servers");
  if (
    servers.filter((server) =>
      ["rejected", "failed", "capacity"].includes(server.applyStatus),
    ).length > applyFailureCount
  )
    fail(path, "apply failure count must include published failures");
  const applyingServers = servers.filter(
    (server) => server.applyStatus === "applying",
  ).length;
  if (
    applyingServers > 1 ||
    (applyingServers > 0 && configurationApply !== "applying")
  )
    fail(path, "only the current single-member step can be applying");
  if (
    runtimeUncertain &&
    (runtimeAlignment !== "unknown" ||
      availability !== "unavailable" ||
      retainedMemberCount !== 0 ||
      applyFailureCount !== 0 ||
      servers.some(
        (server) =>
          server.applyStatus !== "unknown" ||
          server.taskReferenceCount !== 0 ||
          server.runtimeStatus === "ready" ||
          server.tools.some(
            (tool) => tool.discovered || tool.availableToNewTasks,
          ),
      ))
  )
    fail(
      path,
      "unknown Runtime takeover cannot claim members or tool authority",
    );
  if (
    desiredGeneration === null &&
    (retainedMemberCount !== 0 || applyFailureCount !== 0 || runtimeUncertain)
  )
    fail(path, "unknown desired state cannot publish membership results");
  for (const [index, server] of servers.entries()) {
    const availableTools = server.tools.filter(
      (tool) => tool.availableToNewTasks,
    ).length;
    if ((server.newTaskAccess === "available") !== availableTools > 0)
      fail(
        `${path}.servers[${index}]`,
        "server access must match selected tools",
      );
    if (server.newTaskAccess === "available" && !server.desiredEnabled)
      fail(
        `${path}.servers[${index}]`,
        "disabled desired server cannot expose new-task authority",
      );
    if (
      server.newTaskAccess !== "available" &&
      server.tools.some((tool) => tool.availableToNewTasks)
    )
      fail(
        `${path}.servers[${index}]`,
        "blocked server cannot expose authority",
      );
  }
  return {
    availability,
    managementHealth,
    operation,
    configurationApply,
    authorizationOperation,
    desiredGeneration,
    runtimeAlignment,
    redacted: booleanValue(item.redacted, `${path}.redacted`),
    servers,
    retainedMemberCount,
    applyFailureCount,
    runtimeUncertain,
    runtimeTimeoutLimitMs,
    closeWarning,
  };
}
export function decodeSearchCursor(
  value: unknown,
  path: string,
): SearchCursor | null {
  if (value === null) return null;
  const item = object(value, path, [
    "revision",
    "securityEpoch",
    "task",
    "run",
    "part",
    "offset",
  ]);
  const bounded = (value: unknown, p: string) => {
    const id = wireId(value, p);
    u64WireInteger(value, p);
    return id;
  };
  return {
    revision: positiveU64WireId(item.revision, `${path}.revision`),
    securityEpoch: positiveU64WireId(
      item.securityEpoch,
      `${path}.securityEpoch`,
    ),
    task: bounded(item.task, `${path}.task`),
    run: bounded(item.run, `${path}.run`),
    part: bounded(item.part, `${path}.part`),
    offset: bounded(item.offset, `${path}.offset`),
  };
}
export function decodeViewScope(value: unknown, path = "$scope"): ViewScope {
  const item = object(value, path, [
    "taskId",
    "beforeRunId",
    "runLimit",
    "management",
    "search",
    "searchQuery",
    "searchCursor",
    "receipts",
  ]);
  const taskId =
    item.taskId === null ? null : positiveWireId(item.taskId, `${path}.taskId`);
  const beforeRunId =
    item.beforeRunId === null
      ? null
      : positiveWireId(item.beforeRunId, `${path}.beforeRunId`);
  const runLimit = positiveNumber(item.runLimit, `${path}.runLimit`);
  if (
    !Number.isInteger(runLimit) ||
    runLimit > 4 ||
    (beforeRunId !== null && taskId === null)
  )
    fail(path, "invalid history scope");
  const receipts = arrayValue(item.receipts, `${path}.receipts`, (value, p) => {
    const query = object(value, p, ["taskId", "operationId"]);
    const operationId = stringValue(query.operationId, `${p}.operationId`);
    if (!/^[\x21-\x7e]{1,64}$/.test(operationId))
      fail(p, "invalid operation identity");
    return { taskId: positiveWireId(query.taskId, `${p}.taskId`), operationId };
  });
  if (
    receipts.length > 64 ||
    new Set(receipts.map((query) => `${query.taskId}:${query.operationId}`))
      .size !== receipts.length
  )
    fail(path, "invalid receipt query bounds");
  const search = booleanValue(item.search, `${path}.search`);
  const searchQuery = stringValue(item.searchQuery, `${path}.searchQuery`);
  const searchCursor = decodeSearchCursor(
    item.searchCursor,
    `${path}.searchCursor`,
  );
  if (
    new TextEncoder().encode(searchQuery).length > 256 ||
    (!search && (searchQuery !== "" || searchCursor !== null))
  )
    fail(path, "invalid search bounds");
  return {
    receipts,
    taskId,
    beforeRunId,
    runLimit,
    search,
    searchQuery,
    searchCursor,
    management: enumValue(item.management, `${path}.management`, [
      "none",
      "skills",
      "mcp",
      "schedules",
    ] as const),
  };
}

function manifestIdentity(value: unknown, path: string) {
  const item = record(value, path);
  return {
    id: positiveWireId(item.id, `${path}.id`),
    contentVersion: positiveU64WireId(
      item.contentVersion,
      `${path}.contentVersion`,
    ),
    item,
    path,
  };
}

type ManifestEntry = ReturnType<typeof manifestIdentity>;

function decodeRunManifest({
  item,
  path,
  id,
  contentVersion,
}: ManifestEntry): RunManifest {
  exactKeys(item, path, [
    "id",
    "contentVersion",
    "phase",
    "permissionProfile",
    "permissionInteraction",
    "submittedAtUnixMs",
    "excerpt",
    "terminal",
  ]);
  const phase = enumValue(item.phase, `${path}.phase`, runPhases);
  const terminal = decodeRunTerminal(item.terminal, `${path}.terminal`);
  validateRunTerminalState(phase, terminal, path);
  const excerpt =
    item.excerpt === null ? null : stringValue(item.excerpt, `${path}.excerpt`);
  // Product folds whitespace and cuts on a code point boundary; anything
  // longer or still carrying line breaks is not an excerpt it produced.
  if (
    excerpt !== null &&
    (new TextEncoder().encode(excerpt).length > runExcerptMaxBytes ||
      /[\t\n\r]/.test(excerpt))
  )
    fail(`${path}.excerpt`, "expected a folded excerpt within its bound");
  return {
    contentVersion,
    id,
    phase,
    submittedAtUnixMs: decodeSubmittedAtUnixMs(
      item.submittedAtUnixMs,
      `${path}.submittedAtUnixMs`,
    ),
    excerpt,
    terminal,
    permissionProfile: enumValue(
      item.permissionProfile,
      `${path}.permissionProfile`,
      permissionProfiles,
    ),
    permissionInteraction: enumValue(
      item.permissionInteraction,
      `${path}.permissionInteraction`,
      permissionInteractions,
    ),
  };
}
function decodeSharedCopy(value: unknown, path: string): SharedCopyView {
  const item = object(value, path, [
    "published",
    "archiving",
    "deletionHeld",
    "refused",
  ]);
  const refused =
    item.refused === null
      ? null
      : object(item.refused, `${path}.refused`, ["change", "why"]);
  return {
    published: booleanValue(item.published, `${path}.published`),
    archiving: booleanValue(item.archiving, `${path}.archiving`),
    deletionHeld: booleanValue(item.deletionHeld, `${path}.deletionHeld`),
    refused: refused && {
      change: enumValue(
        refused.change,
        `${path}.refused.change`,
        sharedChanges,
      ),
      why: enumValue(refused.why, `${path}.refused.why`, sharedChangeRefusals),
    },
  };
}
function decodeTaskSummary(value: unknown, path: string): TaskSummary {
  const item = record(value, path);
  const hasReplyTime = Object.hasOwn(item, "lastReplyAtUnixMs");
  const isShared = Object.hasOwn(item, "sharedCopy");
  exactKeys(item, path, [
    "id",
    "signal",
    "archiveBlocker",
    "deleteBlocker",
    "recentOrder",
    "title",
    "workspaceId",
    "projectId",
    "archived",
    "pinned",
    "lifecycle",
    "deletionStatus",
    "historyReadOnly",
    "permissionReviewState",
    "currentRunPhase",
    "activeOperation",
    "activeCompactPhase",
    "lastCompactPhase",
    "latestTerminal",
    "unreadCompletionRunId",
    ...(hasReplyTime ? ["lastReplyAtUnixMs"] : []),
    ...(Object.hasOwn(item, "sharing") ? ["sharing"] : []),
    ...(Object.hasOwn(item, "startedBy") ? ["startedBy"] : []),
    ...(isShared ? ["sharedCopy"] : []),
  ]);
  const operation =
    item.activeOperation === null
      ? null
      : object(item.activeOperation, `${path}.activeOperation`, ["kind", "id"]);
  const terminal =
    item.latestTerminal === null
      ? null
      : object(item.latestTerminal, `${path}.latestTerminal`, [
          "outcome",
          "cause",
        ]);
  const summary: TaskSummary = {
    id: positiveWireId(item.id, `${path}.id`),
    archiveBlocker: nullableEnum(
      item.archiveBlocker,
      `${path}.archiveBlocker`,
      taskActionBlockers,
    ),
    deleteBlocker: nullableEnum(
      item.deleteBlocker,
      `${path}.deleteBlocker`,
      taskActionBlockers,
    ),
    recentOrder: positiveWireId(item.recentOrder, `${path}.recentOrder`),
    title: stringValue(item.title, `${path}.title`),
    projectId:
      item.projectId === null
        ? null
        : positiveWireId(item.projectId, `${path}.projectId`),
    workspaceId: positiveWireId(item.workspaceId, `${path}.workspaceId`),
    archived: booleanValue(item.archived, `${path}.archived`),
    pinned: booleanValue(item.pinned, `${path}.pinned`),
    lifecycle: enumValue(item.lifecycle, `${path}.lifecycle`, taskLifecycles),
    deletionStatus: enumValue(item.deletionStatus, `${path}.deletionStatus`, [
      "idle",
      "deleting",
      "failed",
    ] as const),
    historyReadOnly: booleanValue(
      item.historyReadOnly,
      `${path}.historyReadOnly`,
    ),
    signal: nullableEnum(item.signal, `${path}.signal`, taskNavigationSignals),
    permissionReviewState: enumValue(
      item.permissionReviewState,
      `${path}.permissionReviewState`,
      ["idle", "reviewing", "needs_user"] as const,
    ),
    currentRunPhase: nullableEnum(
      item.currentRunPhase,
      `${path}.currentRunPhase`,
      nonTerminalRunPhases,
    ),
    activeOperation:
      operation === null
        ? null
        : {
            kind: enumValue(operation.kind, `${path}.activeOperation.kind`, [
              "run",
              "compact",
              "restore",
            ] as const),
            id: positiveWireId(operation.id, `${path}.activeOperation.id`),
          },
    activeCompactPhase: nullableEnum(
      item.activeCompactPhase,
      `${path}.activeCompactPhase`,
      compactPhases,
    ),
    lastCompactPhase: nullableEnum(
      item.lastCompactPhase,
      `${path}.lastCompactPhase`,
      compactPhases,
    ),
    latestTerminal:
      terminal === null
        ? null
        : {
            outcome: enumValue(
              terminal.outcome,
              `${path}.latestTerminal.outcome`,
              runOutcomes,
            ),
            cause: nullableEnum(
              terminal.cause,
              `${path}.latestTerminal.cause`,
              runCauses,
            ),
          },
    unreadCompletionRunId:
      item.unreadCompletionRunId === null
        ? null
        : positiveWireId(
            item.unreadCompletionRunId,
            `${path}.unreadCompletionRunId`,
          ),
  };
  if (Object.hasOwn(item, "sharing"))
    summary.sharing = decodeTaskSharingRow(item.sharing, `${path}.sharing`);
  if (Object.hasOwn(item, "startedBy")) {
    const at = `${path}.startedBy`;
    const by = object(item.startedBy, at, ["taskId", "runId"]);
    summary.startedBy = {
      taskId: positiveWireId(by.taskId, `${at}.taskId`),
      runId: positiveWireId(by.runId, `${at}.runId`),
    };
  }
  if (hasReplyTime) {
    const timestampPath = `${path}.lastReplyAtUnixMs`;
    const timestamp = positiveWireId(item.lastReplyAtUnixMs, timestampPath);
    if (!summary.archived || BigInt(timestamp) > 8640000000000000n)
      fail(timestampPath, "invalid archived reply timestamp");
    summary.lastReplyAtUnixMs = timestamp;
  }
  if (isShared)
    summary.sharedCopy = decodeSharedCopy(
      item.sharedCopy,
      `${path}.sharedCopy`,
    );
  if (summary.deletionStatus === "deleting" && summary.lifecycle !== "closing")
    fail(path, "invalid deletion facts");
  if (
    summary.unreadCompletionRunId !== null &&
    (summary.archived || summary.latestTerminal?.outcome !== "completed")
  )
    fail(path, "invalid completion receipt");
  if (
    (summary.activeOperation?.kind === "run") !==
    (summary.currentRunPhase !== null)
  )
    fail(path, "inconsistent active Run");
  if (
    (summary.activeOperation?.kind === "compact") !==
    (summary.activeCompactPhase !== null)
  )
    fail(path, "inconsistent active Compact");
  return summary;
}
export function decodeViewVersions(value: unknown): ViewVersions {
  const item = object(value, "$.blockVersions", viewBlockNames);
  return Object.fromEntries(
    viewBlockNames.map((name) => [
      name,
      positiveU64WireId(item[name], `$.blockVersions.${name}`),
    ]),
  ) as ViewVersions;
}
export function decodeInboxView(value: unknown) {
  const path = "$.inbox";
  const result = decodeInboxViewWire(value, path);
  const counted =
    result.state === "ready" ||
    result.state === "unreachable" ||
    result.state === "checking";
  if (result.unreadTotal !== null && !counted)
    fail(path, "unread count without a usable connection");
  if (result.diagnostic !== null && result.state !== "unreachable")
    fail(path, "diagnostics without a failed request");
  if (result.state === "unavailable" && result.conversations.length !== 0)
    fail(path, "conversations without a connection");
  const peers = new Set<string>();
  for (const conversation of result.conversations) {
    if (peers.has(conversation.peerId)) fail(path, "duplicate conversation");
    peers.add(conversation.peerId);
    const latest = conversation.latest;
    if (latest && (latest.unavailable === null) === (latest.direction === null))
      fail(path, "inconsistent latest message");
  }
  return result;
}
type InboxMessageWire = ReturnType<
  typeof decodeInboxConversationPageWire
>["messages"][number];
/** A message has its content; an unavailable one has a reason and none. */
function checkInboxMessage(path: string, message: InboxMessageWire) {
  const unavailable = message.kind === "unavailable";
  if (unavailable !== (message.unavailableReason !== null))
    fail(path, "inconsistent unavailable message");
  if (
    unavailable &&
    (message.direction !== null ||
      message.fromPeerId !== null ||
      message.text !== "" ||
      message.recipients.length !== 0 ||
      message.taskIds.length !== 0)
  )
    fail(path, "content in an unavailable message");
  if (
    !unavailable &&
    (message.direction === null ||
      message.fromPeerId === null ||
      message.fromName === null)
  )
    fail(path, "message without its sender");
}
export function decodeInboxConversationPage(value: unknown) {
  const path = "$.result";
  const result = decodeInboxConversationPageWire(value, path);
  if (result.state !== "ready" && result.messages.length !== 0)
    fail(path, "messages without a ready answer");
  uniqueKeys(
    path,
    result.messages.map((message) => message.id),
    "message",
  );
  for (const message of result.messages) checkInboxMessage(path, message);
  return result;
}
function uniqueKeys(
  path: string,
  keys: readonly string[],
  what: "message" | "sub-task" | "project file" | "file category" | "member",
) {
  if (new Set(keys).size !== keys.length) fail(path, `duplicate ${what}`);
}
/** A ready detail is exactly one of a task, a shared file or a project. */
export function decodeInboxTaskDetail(value: unknown) {
  const path = "$.result";
  const result = decodeInboxTaskDetailWire(value, path);
  const present = [result.task, result.file, result.project].filter(
    (item) => item !== null,
  ).length;
  if (present !== (result.state === "ready" ? 1 : 0))
    fail(path, "inconsistent task detail");
  if (result.task) {
    uniqueKeys(
      path,
      result.task.children.map((child) => child.id),
      "sub-task",
    );
  }
  if (result.project) {
    uniqueKeys(
      path,
      result.project.files.map((file) => file.id),
      "project file",
    );
    uniqueKeys(
      path,
      result.project.fileTags.map((tag) => tag.tag),
      "file category",
    );
  }
  return result;
}
export function decodeInboxFileOpen(value: unknown) {
  return decodeInboxFileOpenWire(value, "$.result");
}
export function decodeInboxSendResult(value: unknown) {
  const result = decodeInboxSendResultWire(value, "$.result");
  if (result.state !== "sent" && result.message !== null)
    fail("$.result", "a message that was not sent");
  if (result.message) checkInboxMessage("$.result", result.message);
  return result;
}
export function decodeInboxPeople(value: unknown) {
  const path = "$.result";
  const result = decodeInboxPeopleWire(value, path);
  if (result.state !== "ready" && result.people.length !== 0)
    fail(path, "members without a ready answer");
  uniqueKeys(
    path,
    result.people.map((member) => member.peerId),
    "member",
  );
  return result;
}
/** `metawork.inbox.retry`, `metawork.inbox.loadEarlier` and `metawork.inbox.markRead` answer alike. */
export function decodeInboxCommandResult(value: unknown) {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "accepted",
      "rejected",
      "unavailable",
    ] as const),
  };
}
// Bind both pages before decoding either one's content. A malformed field is
// local, but two valid, conflicting projections invalidate the whole view.
function bindRunPage(
  value: unknown,
  path: string,
  expected: ManifestEntry[],
  mismatch:
    "Run page disagrees with its manifest" | "history Run manifest mismatch",
) {
  if (!Array.isArray(value) || value.length !== expected.length)
    fail(path, "missing or unexpected Run page");
  let malformed: WireDecodeError | undefined;
  for (const [i, fact] of expected.entries()) {
    const runPath = `${path}[${i}]`;
    const run = record(value[i], runPath);
    if (run.id !== fact.id) fail(path, "missing or unexpected Run page");
    function differs(
      key: keyof RunManifest,
      decode: (raw: unknown, path: string) => unknown,
    ) {
      if (run[key] === fact.item[key]) return false;
      try {
        const left = decode(run[key], `${runPath}.${key}`);
        const right = decode(fact.item[key], `${fact.path}.${key}`);
        return JSON.stringify(left) !== JSON.stringify(right);
      } catch (error) {
        if (!(error instanceof WireDecodeError)) throw error;
        // Continue checking the other shared facts and page associations.
        malformed ??= error;
        return false;
      }
    }
    if (
      differs("phase", (v, p) => enumValue(v, p, runPhases)) ||
      differs("permissionProfile", (v, p) =>
        enumValue(v, p, permissionProfiles),
      ) ||
      differs("permissionInteraction", (v, p) =>
        enumValue(v, p, permissionInteractions),
      ) ||
      differs("submittedAtUnixMs", decodeSubmittedAtUnixMs) ||
      differs("terminal", decodeRunTerminal)
    )
      fail(runPath, mismatch);
  }
  return () => {
    if (malformed) throw malformed;
    return arrayValue(value, path, decodeRun);
  };
}

function bindHistoryPage(
  value: unknown,
  scope: ViewScope,
  manifest: ManifestEntry[],
) {
  if (value === null) {
    if (scope.beforeRunId !== null)
      fail("$.historyPage", "missing requested history page");
    return null;
  }
  if (scope.beforeRunId === null)
    fail("$.historyPage", "unsolicited history page");
  const page = object(value, "$.historyPage", [
    "beforeRunId",
    "nextBeforeRunId",
    "runs",
  ]);
  const beforeRunId = positiveWireId(
    page.beforeRunId,
    "$.historyPage.beforeRunId",
  );
  const nextBeforeRunId =
    page.nextBeforeRunId === null
      ? null
      : positiveWireId(page.nextBeforeRunId, "$.historyPage.nextBeforeRunId");
  const cursor = manifest.findIndex((run) => run.id === beforeRunId);
  if (beforeRunId !== scope.beforeRunId || cursor === -1)
    fail("$.historyPage", "history cursor association mismatch");
  const expected = manifest.slice(Math.max(0, cursor - scope.runLimit), cursor);
  if (nextBeforeRunId !== (cursor > expected.length ? expected[0]!.id : null))
    fail("$.historyPage", "invalid history continuation");
  const decodeRuns = bindRunPage(
    page.runs,
    "$.historyPage.runs",
    expected,
    "history Run manifest mismatch",
  );
  return () => ({ beforeRunId, nextBeforeRunId, runs: decodeRuns() });
}

function decodeNewTasksShared(
  value: unknown,
  path: string,
): NonNullable<AppSnapshot["newTasksShared"]> {
  const item = object(value, path, ["path"]);
  return {
    path: item.path === null ? null : nonEmptyString(item.path, `${path}.path`),
  };
}

function decodeNewTasksNotShared(
  value: unknown,
  path: string,
): NonNullable<AppSnapshot["newTasksNotShared"]> {
  const item = object(value, path, ["reason", "path"]);
  return {
    reason: enumValue(item.reason, `${path}.reason`, newTasksNotSharedReasons),
    path: item.path === null ? null : nonEmptyString(item.path, `${path}.path`),
  };
}

export function decodeAppSnapshot(
  value: unknown,
  requested?: ViewScope,
): AppSnapshot {
  const view = object(value, "$", [
    "revision",
    "securityEpoch",
    "historyEpoch",
    "blockVersions",
    "reusedBlocks",
    "scope",
    "context",
    "workspaces",
    "taskIndex",
    "taskPage",
    "historyPage",
    "management",
    "searchIndex",
    "receipts",
  ]);
  const blockVersions = decodeViewVersions(view.blockVersions);
  if (
    arrayValue(view.reusedBlocks, "$.reusedBlocks", (item) => item).length !== 0
  )
    fail("$.reusedBlocks", "blocks must be materialized before decode");
  const scope = decodeViewScope(view.scope, "$.scope");
  if (requested && !sameViewScope(scope, requested))
    fail("$.scope", "Product view scope mismatch");
  const revision = wireId(view.revision, "$.revision");
  const securityEpoch = positiveU64WireId(
    view.securityEpoch,
    "$.securityEpoch",
  );
  const historyEpoch = positiveU64WireId(view.historyEpoch, "$.historyEpoch");
  const told = record(view.context, "$.context");
  const tellsShared = Object.hasOwn(told, "newTasksShared");
  const tellsNotShared = Object.hasOwn(told, "newTasksNotShared");
  if (tellsShared && tellsNotShared)
    fail("$.context", "new Tasks are either shared or not");
  const tellsFolder = Object.hasOwn(told, "sharedFolder");
  const root = object(view.context, "$.context", [
    ...(tellsShared ? ["newTasksShared"] : []),
    ...(tellsNotShared ? ["newTasksNotShared"] : []),
    ...(tellsFolder ? ["sharedFolder"] : []),
    "execution",
    "capabilities",
    "permissions",
    "account",
    "inbox",
    "models",
    "newTaskAdmission",
    "metaskStopTargets",
    "automaticWorkspaceRoot",
    "mcpConnectors",
    "mcpInstallation",
    "officeComponent",
  ]);
  const metaskStopTargets = root.metaskStopTargets;
  if (
    typeof metaskStopTargets !== "number" ||
    !Number.isSafeInteger(metaskStopTargets) ||
    metaskStopTargets < 0
  )
    fail("$.context.metaskStopTargets", "must be a non-negative integer");
  const management = object(view.management, "$.management", ["kind", "value"]);
  if (
    management.kind !== scope.management ||
    (management.kind === "none" && management.value !== null)
  )
    fail("$.management", "unexpected management scope");
  const automaticRootItem = object(
    root.automaticWorkspaceRoot,
    "$.automaticWorkspaceRoot",
    [
      "generation",
      "mode",
      "canonicalRoot",
      "health",
      "redacted",
      "canChoose",
      "canReset",
      "canRetry",
    ],
  );
  const automaticWorkspaceRoot = {
    generation: positiveWireId(
      automaticRootItem.generation,
      "$.automaticWorkspaceRoot.generation",
    ),
    mode:
      automaticRootItem.mode === null
        ? null
        : enumValue(automaticRootItem.mode, "$.automaticWorkspaceRoot.mode", [
            "system_default",
            "custom",
          ] as const),
    canonicalRoot:
      automaticRootItem.canonicalRoot === null
        ? null
        : nonEmptyString(
            automaticRootItem.canonicalRoot,
            "$.automaticWorkspaceRoot.canonicalRoot",
          ),
    health: enumValue(
      automaticRootItem.health,
      "$.automaticWorkspaceRoot.health",
      [
        "ready",
        "path_unavailable",
        "persistence_unavailable",
        "read_failed",
        "corrupt",
        "write_failed",
        "outcome_unknown",
      ] as const,
    ),
    redacted: booleanValue(
      automaticRootItem.redacted,
      "$.automaticWorkspaceRoot.redacted",
    ),
    canChoose: booleanValue(
      automaticRootItem.canChoose,
      "$.automaticWorkspaceRoot.canChoose",
    ),
    canReset: booleanValue(
      automaticRootItem.canReset,
      "$.automaticWorkspaceRoot.canReset",
    ),
    canRetry: booleanValue(
      automaticRootItem.canRetry,
      "$.automaticWorkspaceRoot.canRetry",
    ),
  };
  if (
    automaticWorkspaceRoot.mode === null &&
    automaticWorkspaceRoot.canonicalRoot !== null
  )
    fail(
      "$.automaticWorkspaceRoot.canonicalRoot",
      "untrusted root cannot expose a canonical path",
    );
  if (
    automaticWorkspaceRoot.mode !== null &&
    automaticWorkspaceRoot.canonicalRoot === null
  )
    fail(
      "$.automaticWorkspaceRoot.canonicalRoot",
      "trusted root must expose its canonical path",
    );
  if (
    automaticWorkspaceRoot.health === "ready" &&
    automaticWorkspaceRoot.mode === null
  )
    fail(
      "$.automaticWorkspaceRoot.mode",
      "ready root must expose a trusted mode",
    );
  if (
    automaticWorkspaceRoot.canRetry &&
    automaticWorkspaceRoot.health !== "path_unavailable"
  )
    fail(
      "$.automaticWorkspaceRoot.canRetry",
      "retry authority requires unavailable-path health",
    );
  if (
    automaticWorkspaceRoot.redacted &&
    automaticWorkspaceRoot.canonicalRoot === null
  )
    fail(
      "$.automaticWorkspaceRoot.redacted",
      "redaction requires a projected path",
    );
  const capabilityItem = object(root.capabilities, "$.capabilities", [
    "taskHistoryPersistence",
    "taskHistoryPersistenceHealth",
    "taskHistoryRecoveryAvailable",
    "retainedTaskHistoryCount",
    "conversationRecovery",
    "executionRebind",
    "structuredPlan",
    "typedOutputs",
    "typedFileChanges",
    "persistentWorkspacePermissions",
    "permissionProfiles",
    "automaticWorkspaces",
    "scheduledTasks",
    "scheduledTaskPersistence",
    "scheduledTaskPersistenceHealth",
    "scheduledTaskRecoveryAvailable",
    "backgroundScheduleWake",
    "localSkillManagement",
    "skillManagementHealth",
    "composerSkillVersion",
    "managementSkillVersion",
    "customProviderManagement",
    "customProviderSecretCapture",
    "customModelTest",
    "mcpManagement",
    "mcpConnectionApproval",
    "mcpSecretCapture",
    "mcpSecretMaxBytes",
    "mcpOAuth",
    "attachments",
  ]);
  const attachmentCapability = object(
    capabilityItem.attachments,
    "$.capabilities.attachments",
    ["enabled", "imageFormats", "maxFiles", "maxFileBytes", "maxStagedBytes"],
  );
  const capabilities = {
    taskHistoryPersistence: booleanValue(
      capabilityItem.taskHistoryPersistence,
      "$.capabilities.taskHistoryPersistence",
    ),
    taskHistoryPersistenceHealth: enumValue(
      capabilityItem.taskHistoryPersistenceHealth,
      "$.capabilities.taskHistoryPersistenceHealth",
      [
        "unavailable",
        "ready",
        "degraded",
        "read_failed",
        "corrupt",
        "write_failed",
        "outcome_unknown",
      ] as const,
    ),
    taskHistoryRecoveryAvailable: booleanValue(
      capabilityItem.taskHistoryRecoveryAvailable,
      "$.capabilities.taskHistoryRecoveryAvailable",
    ),
    retainedTaskHistoryCount: wireId(
      capabilityItem.retainedTaskHistoryCount,
      "$.capabilities.retainedTaskHistoryCount",
    ),
    conversationRecovery: booleanValue(
      capabilityItem.conversationRecovery,
      "$.capabilities.conversationRecovery",
    ),
    executionRebind: booleanValue(
      capabilityItem.executionRebind,
      "$.capabilities.executionRebind",
    ),
    structuredPlan: booleanValue(
      capabilityItem.structuredPlan,
      "$.capabilities.structuredPlan",
    ),
    typedOutputs: booleanValue(
      capabilityItem.typedOutputs,
      "$.capabilities.typedOutputs",
    ),
    typedFileChanges: booleanValue(
      capabilityItem.typedFileChanges,
      "$.capabilities.typedFileChanges",
    ),
    persistentWorkspacePermissions: booleanValue(
      capabilityItem.persistentWorkspacePermissions,
      "$.capabilities.persistentWorkspacePermissions",
    ),
    permissionProfiles: booleanValue(
      capabilityItem.permissionProfiles,
      "$.capabilities.permissionProfiles",
    ),
    automaticWorkspaces: booleanValue(
      capabilityItem.automaticWorkspaces,
      "$.capabilities.automaticWorkspaces",
    ),
    scheduledTasks: booleanValue(
      capabilityItem.scheduledTasks,
      "$.capabilities.scheduledTasks",
    ),
    scheduledTaskPersistence: booleanValue(
      capabilityItem.scheduledTaskPersistence,
      "$.capabilities.scheduledTaskPersistence",
    ),
    scheduledTaskPersistenceHealth: enumValue(
      capabilityItem.scheduledTaskPersistenceHealth,
      "$.capabilities.scheduledTaskPersistenceHealth",
      [
        "unavailable",
        "ready",
        "read_failed",
        "corrupt",
        "write_failed",
        "outcome_unknown",
      ] as const,
    ),
    scheduledTaskRecoveryAvailable: booleanValue(
      capabilityItem.scheduledTaskRecoveryAvailable,
      "$.capabilities.scheduledTaskRecoveryAvailable",
    ),
    backgroundScheduleWake: booleanValue(
      capabilityItem.backgroundScheduleWake,
      "$.capabilities.backgroundScheduleWake",
    ),
    localSkillManagement: booleanValue(
      capabilityItem.localSkillManagement,
      "$.capabilities.localSkillManagement",
    ),
    composerSkillVersion: u64WireInteger(
      capabilityItem.composerSkillVersion,
      "$.capabilities.composerSkillVersion",
    ),
    managementSkillVersion: u64WireInteger(
      capabilityItem.managementSkillVersion,
      "$.capabilities.managementSkillVersion",
    ),
    skillManagementHealth: enumValue(
      capabilityItem.skillManagementHealth,
      "$.capabilities.skillManagementHealth",
      [
        "unavailable",
        "ready",
        "read_failed",
        "corrupt",
        "write_failed",
        "outcome_unknown",
      ] as const,
    ),
    customProviderManagement: booleanValue(
      capabilityItem.customProviderManagement,
      "$.capabilities.customProviderManagement",
    ),
    customProviderSecretCapture: booleanValue(
      capabilityItem.customProviderSecretCapture,
      "$.capabilities.customProviderSecretCapture",
    ),
    customModelTest: booleanValue(
      capabilityItem.customModelTest,
      "$.capabilities.customModelTest",
    ),
    mcpManagement: booleanValue(
      capabilityItem.mcpManagement,
      "$.capabilities.mcpManagement",
    ),
    mcpConnectionApproval: booleanValue(
      capabilityItem.mcpConnectionApproval,
      "$.capabilities.mcpConnectionApproval",
    ),
    mcpSecretCapture: booleanValue(
      capabilityItem.mcpSecretCapture,
      "$.capabilities.mcpSecretCapture",
    ),
    mcpSecretMaxBytes: nonNegativeNumber(
      capabilityItem.mcpSecretMaxBytes,
      "$.capabilities.mcpSecretMaxBytes",
    ),
    mcpOAuth: booleanValue(capabilityItem.mcpOAuth, "$.capabilities.mcpOAuth"),
    attachments: {
      enabled: booleanValue(
        attachmentCapability.enabled,
        "$.capabilities.attachments.enabled",
      ),
      imageFormats: arrayValue(
        attachmentCapability.imageFormats,
        "$.capabilities.attachments.imageFormats",
        (format, formatPath) =>
          enumValue(format, formatPath, ["png", "jpeg", "webp"] as const),
      ),
      maxFiles: positiveWireId(
        attachmentCapability.maxFiles,
        "$.capabilities.attachments.maxFiles",
      ),
      maxFileBytes: positiveWireId(
        attachmentCapability.maxFileBytes,
        "$.capabilities.attachments.maxFileBytes",
      ),
      maxStagedBytes: positiveWireId(
        attachmentCapability.maxStagedBytes,
        "$.capabilities.attachments.maxStagedBytes",
      ),
    },
  };
  if (
    capabilities.attachments.enabled !==
      (capabilities.attachments.imageFormats.length === 3) ||
    (capabilities.attachments.enabled &&
      capabilities.attachments.imageFormats.join(",") !== "png,jpeg,webp")
  )
    fail(
      "$.capabilities.attachments",
      "attachment formats must match the enabled policy",
    );
  if (
    capabilities.taskHistoryPersistence !==
    (capabilities.taskHistoryPersistenceHealth === "ready" ||
      capabilities.taskHistoryPersistenceHealth === "degraded")
  )
    fail(
      "$.capabilities.taskHistoryPersistence",
      "Task history persistence availability and health must agree",
    );
  if (
    capabilities.taskHistoryRecoveryAvailable &&
    !["read_failed", "corrupt", "write_failed", "outcome_unknown"].includes(
      capabilities.taskHistoryPersistenceHealth,
    )
  )
    fail(
      "$.capabilities.taskHistoryRecoveryAvailable",
      "Task history recovery requires recoverable persistence health",
    );
  if (
    capabilities.scheduledTaskRecoveryAvailable &&
    !["read_failed", "corrupt", "write_failed", "outcome_unknown"].includes(
      capabilities.scheduledTaskPersistenceHealth,
    )
  )
    fail(
      "$.capabilities.scheduledTaskRecoveryAvailable",
      "Scheduled Task recovery requires recoverable persistence health",
    );
  const permissionItem = object(root.permissions, "$.permissions", [
    "availableProfiles",
    "defaultProfile",
    "availableModes",
    "defaultMode",
  ]);
  const availableProfiles = arrayValue(
    permissionItem.availableProfiles,
    "$.permissions.availableProfiles",
    (profile, profilePath) =>
      enumValue(profile, profilePath, permissionProfiles),
  );
  if (new Set(availableProfiles).size !== availableProfiles.length)
    fail("$.permissions.availableProfiles", "profiles must be unique");
  if (
    (!capabilities.permissionProfiles && availableProfiles.length !== 0) ||
    (capabilities.permissionProfiles &&
      availableProfiles.length !== permissionProfiles.length)
  )
    fail(
      "$.permissions.availableProfiles",
      "profile capability and available profiles must agree",
    );
  if (
    capabilities.permissionProfiles &&
    permissionProfiles.some((profile) => !availableProfiles.includes(profile))
  )
    fail(
      "$.permissions.availableProfiles",
      "enabled profile capability must expose the complete admitted set",
    );
  const permissions = {
    availableModes: arrayValue(
      permissionItem.availableModes,
      "$.permissions.availableModes",
      (mode, modePath) => enumValue(mode, modePath, approvalModes),
    ),
    defaultMode: enumValue(
      permissionItem.defaultMode,
      "$.permissions.defaultMode",
      approvalModes,
    ),
    availableProfiles,
    defaultProfile: enumValue(
      permissionItem.defaultProfile,
      "$.permissions.defaultProfile",
      permissionProfiles,
    ),
  };
  if (
    new Set(permissions.availableModes).size !==
      permissions.availableModes.length ||
    (capabilities.permissionProfiles
      ? approvalModes.some((mode) => !permissions.availableModes.includes(mode))
      : permissions.availableModes.length !== 0) ||
    (permissions.defaultMode === "full_access") !==
      (permissions.defaultProfile === "full_access")
  )
    fail("$.permissions", "approval modes and execution profiles must agree");
  const workspaces = arrayValue(
    view.workspaces,
    "$.workspaces",
    decodeWorkspace,
  );
  const taskIndex = arrayValue(
    view.taskIndex,
    "$.taskIndex",
    decodeTaskSummary,
  );
  const receipts = arrayValue(view.receipts, "$.receipts", (value, path) => {
    const item = object(value, path, ["taskId", "operationId", "observed"]);
    return {
      taskId: positiveWireId(item.taskId, `${path}.taskId`),
      operationId: stringValue(item.operationId, `${path}.operationId`),
      observed: booleanValue(item.observed, `${path}.observed`),
    };
  });
  if (
    receipts.length !== scope.receipts.length ||
    receipts.some(
      (receipt, index) =>
        receipt.taskId !== scope.receipts[index]!.taskId ||
        receipt.operationId !== scope.receipts[index]!.operationId ||
        (receipt.observed &&
          !taskIndex.some((task) => task.id === receipt.taskId)),
    )
  )
    fail("$.receipts", "receipt identity mismatch");
  if ((view.searchIndex !== null) !== scope.search)
    fail("$.searchIndex", "search scope mismatch");
  const searchIndex =
    view.searchIndex === null
      ? null
      : (() => {
          const page = object(view.searchIndex, "$.searchIndex", [
            "stale",
            "results",
            "nextCursor",
          ]);
          const stale = booleanValue(page.stale, "$.searchIndex.stale");
          const results = arrayValue(
            page.results,
            "$.searchIndex.results",
            (value, path) => {
              const hit = object(value, path, [
                "taskId",
                "runId",
                "part",
                "kind",
                "detail",
              ]);
              const taskId = positiveU64WireId(hit.taskId, `${path}.taskId`);
              if (!taskIndex.some((task) => task.id === taskId))
                fail(path, "unknown search Task");
              const runId =
                hit.runId === null
                  ? null
                  : positiveU64WireId(hit.runId, `${path}.runId`);
              const kind = enumValue(hit.kind, `${path}.kind`, [
                "task",
                "instruction",
                "completion",
              ] as const);
              if ((kind === "task") !== (runId === null))
                fail(path, "search kind mismatch");
              const detail = stringValue(hit.detail, `${path}.detail`);
              if (new TextEncoder().encode(detail).length > 512)
                fail(path, "unbounded search snippet");
              return {
                taskId,
                runId,
                part: u64WireInteger(hit.part, `${path}.part`),
                kind,
                detail,
              };
            },
          );
          const nextCursor = decodeSearchCursor(
            page.nextCursor,
            "$.searchIndex.nextCursor",
          );
          if (
            nextCursor &&
            JSON.stringify(nextCursor) === JSON.stringify(scope.searchCursor)
          )
            fail("$.searchIndex", "non-progressing search cursor");
          if (
            results.length > 50 ||
            (stale && (results.length !== 0 || nextCursor !== null)) ||
            new Set(
              results.map((hit) => `${hit.taskId}:${hit.runId}:${hit.part}`),
            ).size !== results.length
          )
            fail("$.searchIndex", "invalid search page");
          return { stale, results, nextCursor };
        })();
  const skillManagement =
    scope.management === "skills"
      ? decodeSkillManagementSummary(management.value, "$.management.value")
      : null;
  const scheduledTasks =
    scope.management === "schedules"
      ? arrayValue(management.value, "$.management.value", decodeScheduledTask)
      : null;
  const mcp =
    scope.management === "mcp"
      ? decodeMcpManagement(management.value, "$.management.value")
      : null;
  if (mcp && !capabilities.mcpManagement) {
    if (
      mcp.availability !== "unavailable" ||
      mcp.managementHealth !== "unavailable" ||
      mcp.operation !== "idle" ||
      mcp.configurationApply !== "idle" ||
      mcp.authorizationOperation.kind !== "idle" ||
      mcp.desiredGeneration !== null ||
      mcp.runtimeAlignment !== "unknown" ||
      mcp.redacted ||
      mcp.servers.length !== 0
    )
      fail("$.mcp", "disabled MCP management must use the unavailable view");
    if (
      capabilities.mcpConnectionApproval ||
      capabilities.mcpSecretCapture ||
      capabilities.mcpOAuth
    )
      fail(
        "$.capabilities",
        "disabled MCP management cannot expose Host MCP effects",
      );
  } else if (mcp?.managementHealth === "unavailable") {
    fail("$.mcp.managementHealth", "enabled MCP management requires its owner");
  }
  if (capabilities.mcpManagement !== capabilities.mcpSecretMaxBytes > 0)
    fail(
      "$.capabilities.mcpSecretMaxBytes",
      "MCP secret byte limit must be positive when management is enabled and zero otherwise",
    );
  if (
    new Set(workspaces.map((workspace) => workspace.id)).size !==
    workspaces.length
  )
    fail("$.workspaces", "Workspace identities must be unique");
  const workspaceIds = new Set(workspaces.map((workspace) => workspace.id));
  for (const task of taskIndex) {
    if (task.projectId === null) continue;
    const project = workspaces.find(
      (workspace) => workspace.id === task.projectId,
    );
    if (project && project.kind !== "manual")
      fail("$.taskIndex", "Task project must reference a Manual Workspace");
  }
  if (new Set(taskIndex.map((task) => task.id)).size !== taskIndex.length)
    fail("$.tasks", "Task identities must be unique");
  if (
    scheduledTasks &&
    new Set(scheduledTasks.map((task) => task.id)).size !==
      scheduledTasks.length
  )
    fail("$.scheduledTasks", "scheduled Task identities must be unique");
  for (const workspace of workspaces) {
    const taskCount = taskIndex.filter(
      (task) => task.workspaceId === workspace.id,
    ).length;
    if (workspace.kind === "automatic" && taskCount !== 1)
      fail(
        "$.workspaces",
        "automatic Workspace must belong to exactly one Task",
      );
  }
  const context = {
    account: decodeAccount(root.account, "$.account"),
    inbox: decodeInboxView(root.inbox),
    models: decodeModels(root.models, "$.models"),
    newTaskAdmission: decodeNewTaskAdmission(
      root.newTaskAdmission,
      "$.newTaskAdmission",
    ),
    metaskStopTargets,
    mcpConnectors: decodeMcpConnectors(
      root.mcpConnectors,
      "$.context.mcpConnectors",
    ),
    mcpInstallation: decodeMcpInstallation(
      root.mcpInstallation,
      "$.context.mcpInstallation",
    ),
    officeComponent: decodeOfficeComponent(
      root.officeComponent,
      "$.context.officeComponent",
    ),
  };
  const summary = taskIndex.find((task) => task.id === scope.taskId);
  if ((summary !== undefined) !== (view.taskPage !== null))
    fail("$.taskPage", "Task presence disagrees with index");
  // Never turn a bad envelope, global block or unbound page into a Task fault.
  // The caller still rejects the entire candidate, including its receipts.
  function taskContent<T>(decode: () => T): T {
    try {
      return decode();
    } catch (error) {
      if (!(error instanceof WireDecodeError) || !summary) throw error;
      throw new TaskDetailContractError(
        summary.id,
        securityEpoch,
        revision,
        error.message,
      );
    }
  }
  let taskPage: AppSnapshot["taskPage"] = null;
  let historyPage: AppSnapshot["historyPage"] = null;
  if (summary) {
    const page = object(view.taskPage, "$.taskPage", [
      "beforeRunId",
      "nextBeforeRunId",
      "runManifest",
      "task",
      "turnStart",
      "officeRequest",
    ]);
    const beforeRunId =
      page.beforeRunId === null
        ? null
        : positiveWireId(page.beforeRunId, "$.taskPage.beforeRunId");
    const nextBeforeRunId =
      page.nextBeforeRunId === null
        ? null
        : positiveWireId(page.nextBeforeRunId, "$.taskPage.nextBeforeRunId");
    const manifest = arrayValue(
      page.runManifest,
      "$.taskPage.runManifest",
      manifestIdentity,
    );
    for (let i = 1; i < manifest.length; i++) {
      const previous = manifest[i - 1]!.id;
      const id = manifest[i]!.id;
      if (previous === id)
        fail("$.taskPage.runManifest", "duplicate Run identity");
      if (BigInt(previous) > BigInt(id))
        fail("$.taskPage.runManifest", "invalid Run order");
    }
    const header = record(page.task, "$.taskPage.task");
    if (header.id !== scope.taskId || beforeRunId !== null)
      fail("$.taskPage", "page identity mismatch");
    const expectedRuns = manifest.slice(-scope.runLimit);
    if (
      nextBeforeRunId !==
      (manifest.length > scope.runLimit ? expectedRuns[0]!.id : null)
    )
      fail("$.taskPage", "invalid next cursor");
    const decodeRuns = bindRunPage(
      header.runs,
      "$.taskPage.task.runs",
      expectedRuns,
      "Run page disagrees with its manifest",
    );
    const decodeHistory = bindHistoryPage(view.historyPage, scope, manifest);
    if (page.officeRequest !== null) {
      const request = record(page.officeRequest, "$.taskPage.officeRequest");
      if (
        positiveU64WireId(request.runId, "$.taskPage.officeRequest.runId") !==
        manifest.at(-1)?.id
      )
        fail("$.taskPage.officeRequest", "not the Task's latest Run");
    }
    if (
      scheduledTasks?.some((schedule) =>
        schedule.occurrences.some(
          (occurrence) => occurrence.taskId === summary.id,
        ),
      ) &&
      manifest.some((run) => run.item.permissionInteraction === "interactive")
    )
      fail(
        "$.scheduledTasks",
        "scheduled occurrence Runs must be noninteractive",
      );
    const operation =
      header.activeOperation === null
        ? null
        : record(header.activeOperation, "$.taskPage.task.activeOperation");
    const headerMatches =
      (
        [
          "recentOrder",
          "title",
          "workspaceId",
          "projectId",
          "archived",
          "lifecycle",
          "deletionStatus",
          "signal",
          "currentRunPhase",
          "permissionReviewState",
          "unreadCompletionRunId",
        ] as const
      ).every((key) => summary[key] === header[key]) &&
      (summary.activeOperation === null) === (operation === null) &&
      summary.activeOperation?.id === operation?.id &&
      summary.activeOperation?.kind === operation?.kind;
    // Preserve the decoder's specific diagnostic for malformed headers, but
    // never attribute a disagreement with the index to Task content alone.
    const decode = () => {
      const runManifest = manifest.map(decodeRunManifest);
      const task = decodeTask(
        page.task,
        "$.taskPage.task",
        runManifest,
        decodeRuns(),
      );
      const officeRequest =
        page.officeRequest === null
          ? null
          : decodeOfficeRequest(page.officeRequest, "$.taskPage.officeRequest");
      const turnStart = decodeTurnStart(page.turnStart, "$.taskPage.turnStart");
      return {
        beforeRunId,
        nextBeforeRunId,
        runManifest,
        task,
        turnStart,
        officeRequest,
      };
    };
    taskPage = headerMatches ? taskContent(decode) : decode();
    if (!headerMatches) fail("$.taskPage", "Task header disagrees with index");
    if (decodeHistory) historyPage = taskContent(decodeHistory);
  } else if (view.historyPage !== null) {
    fail("$.historyPage", "unsolicited history page");
  }
  const tasks = taskPage === null ? [] : [taskPage.task];
  return {
    revision,
    execution: decodeExecutionStatus(root.execution, "$.context.execution"),
    blockVersions,
    securityEpoch,
    historyEpoch,
    scope,
    taskIndex,
    receipts,
    searchIndex,
    taskPage,
    historyPage,
    automaticWorkspaceRoot,
    ...(tellsShared
      ? {
          newTasksShared: decodeNewTasksShared(
            root.newTasksShared,
            "$.context.newTasksShared",
          ),
        }
      : {}),
    ...(tellsNotShared
      ? {
          newTasksNotShared: decodeNewTasksNotShared(
            root.newTasksNotShared,
            "$.context.newTasksNotShared",
          ),
        }
      : {}),
    ...(tellsFolder
      ? {
          sharedFolder: enumValue(
            root.sharedFolder,
            "$.context.sharedFolder",
            sharedFolderStates,
          ),
        }
      : {}),
    capabilities,
    permissions,
    ...context,
    skillManagement,
    mcp,
    workspaces,
    scheduledTasks,
    tasks,
  };
}
export function decodeAccountCommandResult(
  value: unknown,
): AccountCommandResult {
  const item = object(value, "$", ["accepted", "errorCode", "attemptId"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const errorCode = enumValue(item.errorCode, "$.errorCode", accountErrorCodes);
  const attemptId =
    item.attemptId === null
      ? null
      : positiveWireId(item.attemptId, "$.attemptId");
  if (accepted !== (errorCode === "none"))
    fail("$", "accepted and errorCode must agree");
  if (!accepted && attemptId !== null)
    fail("$", "a rejected command cannot expose an attempt");
  return { accepted, errorCode, attemptId };
}
export function decodeReasoningEffortResult(
  value: unknown,
): ReasoningEffortResult {
  const item = object(value, "$", ["accepted", "errorCode"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const errorCode = enumValue(item.errorCode, "$.errorCode", [
    "none",
    "unavailable",
    "read_failed",
    "persistence_failed",
  ] as const);
  if (accepted !== (errorCode === "none"))
    fail("$", "accepted and errorCode must agree");
  return { accepted, errorCode };
}
export function decodeExecutionCommandResult(
  value: unknown,
): ExecutionCommandResult {
  const item = object(value, "$", ["accepted", "errorCode", "attemptId"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const errorCode = enumValue(
    item.errorCode,
    "$.errorCode",
    executionCommandErrorCodes,
  );
  if (item.attemptId !== null) fail("$.attemptId", "expected null");
  if (accepted !== (errorCode === "none"))
    fail("$", "accepted and errorCode must agree");
  return { accepted, errorCode, attemptId: null };
}
export function decodeProviderCreateResult(
  value: unknown,
): ProviderCreateResult {
  const item = object(value, "$", [
    "accepted",
    "errorCode",
    "attemptId",
    "provider",
    "securityEpoch",
  ]);
  const result = decodeExecutionCommandResult({
    accepted: item.accepted,
    errorCode: item.errorCode,
    attemptId: item.attemptId,
  });
  const securityEpoch = positiveU64WireId(
    item.securityEpoch,
    "$.securityEpoch",
  );
  if (!result.accepted) {
    if (item.provider !== null)
      fail("$.provider", "a refused create names no source");
    return { ...result, provider: null, securityEpoch };
  }
  const provider = object(item.provider, "$.provider", [
    "id",
    "providerRevision",
    "sourceGeneration",
    "catalogGeneration",
  ]);
  const id = stringValue(provider.id, "$.provider.id");
  if (id.length === 0 || new TextEncoder().encode(id).length > 128)
    fail("$.provider.id", "invalid source identity");
  return {
    ...result,
    provider: {
      id,
      providerRevision: positiveU64WireId(
        provider.providerRevision,
        "$.provider.providerRevision",
      ),
      sourceGeneration: positiveU64WireId(
        provider.sourceGeneration,
        "$.provider.sourceGeneration",
      ),
      catalogGeneration: positiveU64WireId(
        provider.catalogGeneration,
        "$.provider.catalogGeneration",
      ),
    },
    securityEpoch,
  };
}
export function decodeRendererBridgeConnect(value: unknown) {
  const acceptedValue = booleanValue(
    (value as JsonObject)?.accepted,
    "$.accepted",
  );
  const item = object(value, "$", [
    "accepted",
    "contractId",
    "contractRevision",
    "generation",
    "error",
    ...(acceptedValue ? ["attachmentInput"] : []),
  ]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const contractId = stringValue(item.contractId, "$.contractId");
  const contractRevision = positiveNumber(
    item.contractRevision,
    "$.contractRevision",
  );
  if (accepted) {
    if (item.error !== null) fail("$.error", "expected null");
    const input = object(item.attachmentInput, "$.attachmentInput", [
      "mode",
      "maxChunkBytes",
    ]);
    const mode = enumValue(input.mode, "$.attachmentInput.mode", [
      "native_paths",
      "file_bytes",
    ] as const);
    const maxChunkBytes = positiveWireId(
      input.maxChunkBytes,
      "$.attachmentInput.maxChunkBytes",
    );
    if (BigInt(maxChunkBytes) > 128n * 1024n)
      fail(
        "$.attachmentInput.maxChunkBytes",
        "chunk exceeds Bridge frame budget",
      );
    return {
      accepted: true as const,
      contractId,
      contractRevision,
      generation: positiveWireId(item.generation, "$.generation"),
      attachmentInput: { mode, maxChunkBytes: Number(maxChunkBytes) },
      error: null,
    };
  }
  if (item.generation !== null) fail("$.generation", "expected null");
  return {
    accepted: false as const,
    contractId,
    contractRevision,
    generation: null,
    error: enumValue(item.error, "$.error", rendererBridgeConnectErrors),
  };
}
export function decodeRevisionNotification(value: unknown) {
  const item = object(value, "$", ["generation", "revision", "securityEpoch"]);
  return {
    generation: positiveU64WireId(item.generation, "$.generation"),
    revision: wireId(item.revision, "$.revision"),
    securityEpoch: positiveU64WireId(item.securityEpoch, "$.securityEpoch"),
  };
}
function decodeSignal(value: unknown, keys: readonly string[]): HostSignal {
  const item = object(value, "$", keys);
  const sequence = positiveNumber(item.sequence, "$.sequence");
  stringValue(item.transport, "$.transport");
  stringValue(item.origin, "$.origin");
  booleanValue(item.onMainThread, "$.onMainThread");
  return {
    sequence,
  };
}
export function decodeHostSignalEvent(value: unknown): HostSignal {
  const keys = [
    "sequence",
    "transport",
    "origin",
    "onMainThread",
    "requestBytes",
  ];
  const signal = decodeSignal(value, keys);
  const item = value as JsonObject;
  nonNegativeNumber(item.requestBytes, "$.requestBytes");
  return signal;
}
export function decodeTaskOpenEvent(value: unknown) {
  const item = object(value, "$", ["generation", "taskId"]);
  return {
    generation: positiveWireId(item.generation, "$.generation"),
    taskId: positiveWireId(item.taskId, "$.taskId"),
  };
}
export function decodePingResponse(value: unknown): HostSignal {
  return decodeSignal(value, [
    "sequence",
    "transport",
    "origin",
    "onMainThread",
  ]);
}
export function assertSignalAcknowledged(value: unknown, sequence: number) {
  const item = object(value, "$", [
    "sequence",
    "transport",
    "origin",
    "onMainThread",
  ]);
  if (positiveNumber(item.sequence, "$.sequence") !== sequence)
    fail("$.sequence", "acknowledgement identity mismatch");
  stringValue(item.transport, "$.transport");
  stringValue(item.origin, "$.origin");
  booleanValue(item.onMainThread, "$.onMainThread");
}
export function assertDisconnected(value: unknown, generation: string) {
  const item = object(value, "$", ["generation", "detached"]);
  if (
    positiveWireId(item.generation, "$.generation") !== generation ||
    booleanValue(item.detached, "$.detached") !== true
  )
    fail("$", "disconnect response mismatch");
}
export function assertWindowChromeHandled(value: unknown, generation: string) {
  const item = object(value, "$", ["generation", "handled"]);
  if (
    positiveWireId(item.generation, "$.generation") !== generation ||
    booleanValue(item.handled, "$.handled") !== true
  )
    fail("$", "window chrome acknowledgement mismatch");
}
export type WindowChromeEnvironment = {
  generation: string;
  insets: {
    top: number;
    left: number;
    bottom: number;
    right: number;
  };
  buttons: {
    x: number;
    y: number;
    width: number;
    height: number;
  };
  rendererControls: boolean;
  maximized: boolean;
};
export function decodeWindowChromeEnvironment(
  value: unknown,
): WindowChromeEnvironment {
  const item = object(value, "$", [
    "generation",
    "insets",
    "buttons",
    "rendererControls",
    "maximized",
  ]);
  const insets = object(item.insets, "$.insets", [
    "top",
    "left",
    "bottom",
    "right",
  ]);
  const buttons = object(item.buttons, "$.buttons", [
    "x",
    "y",
    "width",
    "height",
  ]);
  return {
    generation: positiveWireId(item.generation, "$.generation"),
    insets: {
      top: nonNegativeFiniteNumber(insets.top, "$.insets.top"),
      left: nonNegativeFiniteNumber(insets.left, "$.insets.left"),
      bottom: nonNegativeFiniteNumber(insets.bottom, "$.insets.bottom"),
      right: nonNegativeFiniteNumber(insets.right, "$.insets.right"),
    },
    buttons: {
      x: nonNegativeFiniteNumber(buttons.x, "$.buttons.x"),
      y: nonNegativeFiniteNumber(buttons.y, "$.buttons.y"),
      width: nonNegativeFiniteNumber(buttons.width, "$.buttons.width"),
      height: nonNegativeFiniteNumber(buttons.height, "$.buttons.height"),
    },
    rendererControls: booleanValue(item.rendererControls, "$.rendererControls"),
    maximized: booleanValue(item.maximized, "$.maximized"),
  };
}
export function decodeWorkspaceChoice(value: unknown): WorkspaceChoice {
  if (typeof value !== "object" || value === null || Array.isArray(value))
    fail("$", "expected workspace choice object");
  const selected = booleanValue((value as JsonObject).selected, "$.selected");
  if (!selected) {
    object(value, "$", ["selected"]);
    return { selected: false };
  }
  const item = object(value, "$", ["selected", "workspaceId"]);
  return {
    selected: true,
    workspaceId: positiveWireId(item.workspaceId, "$.workspaceId"),
  };
}
function decodeSkillImportScope(
  value: unknown,
  path: string,
): SkillImportScope {
  const item = object(value, path, ["kind", "workspaceId", "workspaceEpoch"]);
  const kind = enumValue(item.kind, `${path}.kind`, [
    "personal",
    "project",
  ] as const);
  if (kind === "personal") {
    if (item.workspaceId !== null || item.workspaceEpoch !== null)
      fail(path, "personal scope cannot carry Workspace authority");
    return { kind, workspaceId: null, workspaceEpoch: null };
  }
  return {
    kind,
    workspaceId: positiveWireId(item.workspaceId, `${path}.workspaceId`),
    workspaceEpoch: positiveWireId(
      item.workspaceEpoch,
      `${path}.workspaceEpoch`,
    ),
  };
}
function decodeSkillImportOperation(
  value: unknown,
  path: string,
): SkillImportOperation {
  const item = object(value, path, [
    "id",
    "preparationRevision",
    "effect",
    "phase",
    "scope",
    "installId",
    "invocationName",
    "reason",
    "canConfirm",
    "canDiscard",
    "blocker",
  ]);
  const operation: SkillImportOperation = {
    id: positiveWireId(item.id, `${path}.id`),
    preparationRevision: positiveWireId(
      item.preparationRevision,
      `${path}.preparationRevision`,
    ),
    effect: enumValue(item.effect, `${path}.effect`, skillImportEffects),
    phase: enumValue(item.phase, `${path}.phase`, skillImportPhases),
    scope: decodeSkillImportScope(item.scope, `${path}.scope`),
    installId:
      item.installId === null
        ? null
        : nonEmptyString(item.installId, `${path}.installId`),
    invocationName: stringValue(item.invocationName, `${path}.invocationName`),
    reason:
      item.reason === null
        ? null
        : enumValue(item.reason, `${path}.reason`, skillMutationReasons),
    canConfirm: booleanValue(item.canConfirm, `${path}.canConfirm`),
    canDiscard: booleanValue(item.canDiscard, `${path}.canDiscard`),
    blocker:
      item.blocker === null
        ? null
        : enumValue(item.blocker, `${path}.blocker`, skillMutationReasons),
  };
  if (
    operation.canConfirm &&
    (!operation.canDiscard ||
      operation.phase !== "prepared" ||
      operation.blocker !== null)
  )
    fail(path, "confirmation requires an unblocked preparation");
  if (operation.canDiscard && operation.phase !== "prepared")
    fail(path, "only preparation can be discarded");
  return operation;
}
export function decodeSkillImportPreview(value: unknown): SkillImportPreview {
  const status = enumValue(record(value, "$").status, "$.status", [
    "cancelled",
    "rejected",
    "prepared",
  ] as const);
  if (status === "cancelled") {
    object(value, "$", ["status"]);
    return { status };
  }
  if (status === "rejected") {
    const item = object(value, "$", ["status", "reason"]);
    return {
      status,
      reason: enumValue(item.reason, "$.reason", skillMutationReasons),
    };
  }
  const item = object(value, "$", [
    "status",
    "previewId",
    "operationId",
    "preparationRevision",
    "sourceKind",
    "scope",
    "effect",
    "installId",
    "invocationName",
    "displayName",
    "description",
    "definition",
    "fileCount",
    "totalBytes",
    "blocker",
  ]);
  const effect = enumValue(item.effect, "$.effect", skillImportEffects);
  const installId =
    item.installId === null
      ? null
      : nonEmptyString(item.installId, "$.installId");
  if ((effect === "update") !== (installId !== null))
    fail("$.installId", "only managed update binds an install identity");
  return {
    status,
    previewId: positiveWireId(item.previewId, "$.previewId"),
    operationId: positiveWireId(item.operationId, "$.operationId"),
    preparationRevision: positiveWireId(
      item.preparationRevision,
      "$.preparationRevision",
    ),
    sourceKind: enumValue(item.sourceKind, "$.sourceKind", [
      "local_package",
      "local_directory",
    ] as const),
    scope: decodeSkillImportScope(item.scope, "$.scope"),
    effect,
    installId,
    invocationName: stringValue(item.invocationName, "$.invocationName"),
    displayName: stringValue(item.displayName, "$.displayName"),
    description: stringValue(item.description, "$.description"),
    definition: stringValue(item.definition, "$.definition"),
    fileCount: positiveNumber(item.fileCount, "$.fileCount"),
    totalBytes: positiveNumber(item.totalBytes, "$.totalBytes"),
    blocker:
      item.blocker === null
        ? null
        : enumValue(item.blocker, "$.blocker", skillMutationReasons),
  };
}
export function decodeMcpMutationResult(value: unknown): McpMutationResult {
  const item = object(value, "$", ["outcome", "desiredGeneration"]);
  const outcome = enumValue(item.outcome, "$.outcome", [
    "unchanged",
    "saved",
    "saved_recovery_required",
    "stale_generation",
    "rejected",
    "indeterminate",
    "busy",
    "cancelled",
    "capability_unavailable",
  ] as const);
  const desiredGeneration =
    item.desiredGeneration === null
      ? null
      : wireId(item.desiredGeneration, "$.desiredGeneration");
  if (outcome === "indeterminate" && desiredGeneration !== null)
    fail(
      "$.desiredGeneration",
      "indeterminate outcome cannot claim generation",
    );
  if (
    [
      "unchanged",
      "saved",
      "saved_recovery_required",
      "stale_generation",
    ].includes(outcome) &&
    desiredGeneration === null
  )
    fail("$.desiredGeneration", "known mutation outcome requires generation");
  return { outcome, desiredGeneration };
}
function decodeMcpAuthorizationFailure(
  value: unknown,
  path: string,
): McpAuthorizationFailure | null {
  if (value === null) return null;
  const item = object(value, path, [
    "step",
    "reason",
    "httpStatus",
    "error",
    "errorDescription",
  ]);
  const httpStatus =
    item.httpStatus === null
      ? null
      : numberValue(item.httpStatus, `${path}.httpStatus`);
  if (httpStatus !== null && (httpStatus < 100 || httpStatus > 599))
    fail(`${path}.httpStatus`, "expected HTTP status");
  const remoteText = (field: unknown, fieldPath: string, maxBytes: number) => {
    if (field === null) return null;
    const text = nonEmptyString(field, fieldPath);
    if (new TextEncoder().encode(text).length > maxBytes)
      fail(fieldPath, "remote text exceeds its bound");
    // Remote text is display-only; the Host has already removed controls.
    if (/[\u0000-\u001f\u007f]/.test(text))
      fail(fieldPath, "remote text contains control characters");
    return text;
  };
  return {
    step: enumValue(item.step, `${path}.step`, mcpAuthorizationFailureSteps),
    reason: enumValue(
      item.reason,
      `${path}.reason`,
      mcpAuthorizationFailureReasons,
    ),
    httpStatus,
    error: remoteText(item.error, `${path}.error`, 64),
    errorDescription: remoteText(
      item.errorDescription,
      `${path}.errorDescription`,
      256,
    ),
  };
}
export function decodeOfficeComponent(
  value: unknown,
  path = "$",
): OfficeComponentView {
  const item = object(value, path, [
    "phase",
    "reason",
    "revision",
    "version",
    "python",
    "bytes",
    "installedBytes",
    "received",
    "cancelledStage",
    "actions",
  ]);
  const phase = enumValue(item.phase, `${path}.phase`, officeComponentPhases);
  const cancelledStage =
    item.cancelledStage === null
      ? null
      : enumValue(item.cancelledStage, `${path}.cancelledStage`, [
          "downloading",
          "verifying",
          "installing",
        ] as const);
  if (cancelledStage !== null && phase !== "cancelled")
    fail(`${path}.cancelledStage`, "a stage without a cancellation");
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, `${path}.reason`, officeComponentFailures);
  if (reason !== null && phase !== "failed" && phase !== "repair_required")
    fail(`${path}.reason`, "a reason without a failure");
  const revision = item.revision;
  if (
    typeof revision !== "number" ||
    !Number.isSafeInteger(revision) ||
    revision < 0 ||
    revision > 0xffffffff
  )
    fail(`${path}.revision`, "must be a u32");
  const actions = arrayValue(item.actions, `${path}.actions`, (entry, at) =>
    enumValue(entry, at, officeComponentActions),
  );
  if (new Set(actions).size !== actions.length)
    fail(`${path}.actions`, "duplicate action");
  return {
    phase,
    reason,
    revision,
    version: stringValue(item.version, `${path}.version`),
    python: stringValue(item.python, `${path}.python`),
    bytes: decimalString(item.bytes, `${path}.bytes`),
    installedBytes: decimalString(
      item.installedBytes,
      `${path}.installedBytes`,
    ),
    received: decimalString(item.received, `${path}.received`),
    cancelledStage,
    actions,
  };
}

function decodeOfficeRequest(value: unknown, path: string): OfficeRequestView {
  const item = object(value, path, ["runId", "requestId", "canDecline"]);
  return {
    runId: positiveU64WireId(item.runId, `${path}.runId`),
    requestId: positiveU64WireId(item.requestId, `${path}.requestId`),
    canDecline: booleanValue(item.canDecline, `${path}.canDecline`),
  };
}

export function decodeOfficeAnswerResult(value: unknown): OfficeAnswerResult {
  const item = object(value, "$", ["accepted"]);
  return { accepted: booleanValue(item.accepted, "$.accepted") };
}

function decodeMcpConnectors(value: unknown, path: string): McpConnector[] {
  const connectors = arrayValue(value, path, (item, itemPath) => {
    const connector = object(item, itemPath, ["namespace", "displayName"]);
    return {
      namespace: nonEmptyString(connector.namespace, `${itemPath}.namespace`),
      displayName: nonEmptyString(
        connector.displayName,
        `${itemPath}.displayName`,
      ),
    };
  });
  if (
    new Set(connectors.map(({ namespace }) => namespace)).size !==
    connectors.length
  )
    fail(path, "connector namespaces must be unique");
  return connectors;
}

export function decodeMcpInstallation(
  value: unknown,
  path = "$",
): McpInstallation {
  const item = object(value, path, ["operations", "notice"]);
  const operations = arrayValue(
    item.operations,
    `${path}.operations`,
    (entry) => entry,
  ).map((value, index) => {
    const p = `${path}.operations[${index}]`;
    const op = object(value, p, [
      "serverId",
      "taskId",
      "runId",
      "revision",
      "desiredGeneration",
      "displayName",
      "phase",
      "failure",
      "authorizationFailure",
      "targetOrigin",
      "command",
      "canCancel",
      "missingCredentials",
    ]);
    const phase = enumValue(op.phase, `${p}.phase`, mcpInstallationPhases);
    const failure =
      op.failure === null
        ? null
        : enumValue(op.failure, `${p}.failure`, mcpInstallationFailures);
    if (failure !== null && phase !== "failed")
      fail(p, "unexpected installation failure");
    const authorizationFailure = decodeMcpAuthorizationFailure(
      op.authorizationFailure,
      `${p}.authorizationFailure`,
    );
    if (authorizationFailure !== null && failure !== "authorization_failed")
      fail(p, "authorization detail without authorization failure");
    return {
      serverId: nonEmptyString(op.serverId, `${p}.serverId`),
      taskId: positiveU64WireId(op.taskId, `${p}.taskId`),
      runId: positiveU64WireId(op.runId, `${p}.runId`),
      revision: positiveU64WireId(op.revision, `${p}.revision`),
      desiredGeneration: positiveU64WireId(
        op.desiredGeneration,
        `${p}.desiredGeneration`,
      ),
      displayName: stringValue(op.displayName, `${p}.displayName`),
      phase,
      failure,
      authorizationFailure,
      targetOrigin:
        op.targetOrigin === null
          ? null
          : stringValue(op.targetOrigin, `${p}.targetOrigin`),
      command:
        op.command === null ? null : stringValue(op.command, `${p}.command`),
      canCancel: booleanValue(op.canCancel, `${p}.canCancel`),
      missingCredentials: arrayValue(
        op.missingCredentials,
        `${p}.missingCredentials`,
        (entry) => entry,
      ).map((name, i) => nonEmptyString(name, `${p}.missingCredentials[${i}]`)),
    };
  });
  const notice =
    item.notice === null
      ? null
      : object(item.notice, `${path}.notice`, ["taskId", "runId", "action"]);
  return {
    operations,
    notice:
      notice === null
        ? null
        : {
            taskId: positiveU64WireId(notice.taskId, `${path}.notice.taskId`),
            runId: positiveU64WireId(notice.runId, `${path}.notice.runId`),
            action: enumValue(notice.action, `${path}.notice.action`, [
              "add",
              "remove",
            ] as const),
          },
  };
}
export function decodeMcpCreateResult(value: unknown): McpCreateResult {
  const item = object(value, "$", ["outcome", "desiredGeneration", "serverId"]);
  const result = decodeMcpMutationResult({
    outcome: item.outcome,
    desiredGeneration: item.desiredGeneration,
  });
  const serverId =
    item.serverId === null ? null : stringValue(item.serverId, "$.serverId");
  if (
    serverId !== null &&
    (serverId.length === 0 || new TextEncoder().encode(serverId).length > 128)
  )
    fail("$.serverId", "invalid server identity");
  if (result.outcome === "saved" && serverId === null)
    fail("$.serverId", "saved create requires identity");
  if (
    serverId !== null &&
    result.outcome !== "saved" &&
    result.outcome !== "saved_recovery_required"
  )
    fail("$.serverId", "unconfirmed create cannot claim identity");
  return { ...result, serverId };
}
export function decodeMcpRefreshResult(value: unknown): McpRefreshResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "started",
      "busy",
      "unavailable",
      "shutting_down",
      "rejected",
    ] as const),
  };
}
export function decodeMcpConfigurationApplyResult(
  value: unknown,
): McpConfigurationApplyResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "started",
      "busy",
      "unavailable",
      "rejected",
    ] as const),
  };
}
export function decodeMcpHttpDraftProbeResult(
  value: unknown,
): McpHttpDraftProbeResult {
  if (
    typeof value === "object" &&
    value !== null &&
    "outcome" in value &&
    value.outcome === "redirected"
  ) {
    const item = object(value, "$", ["outcome", "endpoint"]);
    return {
      outcome: "redirected",
      endpoint: nonEmptyString(item.endpoint, "$.endpoint"),
    };
  }
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "connected",
      "authentication_required",
      "access_denied",
      "oauth_automatic",
      "oauth_existing",
      "failed",
      "busy",
      "rejected",
      "unavailable",
    ] as const),
  };
}

export function decodeMcpHttpDraftAddResult(
  value: unknown,
): McpHttpDraftAddResult {
  if (typeof value === "object" && value !== null && "outcome" in value) {
    const { outcome } = value;
    if (
      outcome === "failed" ||
      (outcome === "busy" && !("desiredGeneration" in value)) ||
      outcome === "unavailable"
    ) {
      object(value, "$", ["outcome"]);
      return { outcome };
    }
  }
  return decodeMcpCreateResult(value);
}

export function decodeMcpConnectionTestResult(
  value: unknown,
): McpConnectionTestResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "started",
      "busy",
      "stale_generation",
      "needs_authentication",
      "rejected",
      "unavailable",
    ] as const),
  };
}
export function decodeMcpAuthorizationResult(
  value: unknown,
): McpAuthorizationResult {
  const item = object(value, "$", ["outcome", "operationId"]);
  const outcome = enumValue(item.outcome, "$.outcome", [
    "started",
    "busy",
    "rejected",
    "stale_generation",
    "capability_unavailable",
  ] as const);
  const operationId =
    item.operationId === null
      ? null
      : nonEmptyString(item.operationId, "$.operationId");
  if ((outcome === "started") !== (operationId !== null))
    fail("$.operationId", "only a started authorization has an operation id");
  return { outcome, operationId };
}
export function decodeMcpAuthorizationCancelResult(
  value: unknown,
): McpAuthorizationCancelResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "cancelled",
      "saved",
      "saved_recovery_required",
      "rejected",
      "indeterminate",
      "capability_unavailable",
    ] as const),
  };
}
export function decodeSkillMutationResult(value: unknown): SkillMutationResult {
  const item = object(value, "$", [
    "accepted",
    "installId",
    "verificationPending",
    "reason",
  ]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const pending = booleanValue(
    item.verificationPending,
    "$.verificationPending",
  );
  if (accepted) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      accepted: true,
      installId: nonEmptyString(item.installId, "$.installId"),
      verificationPending: pending,
      reason: null,
    };
  }
  if (item.installId !== null) fail("$.installId", "expected null");
  if (pending) fail("$.verificationPending", "rejection cannot be pending");
  return {
    accepted: false,
    installId: null,
    verificationPending: false,
    reason: enumValue(item.reason, "$.reason", skillMutationReasons),
  };
}
export function decodeSkillEnablementResult(
  value: unknown,
): SkillEnablementResult {
  const item = object(value, "$", ["applied", "selectionRevision", "reason"]);
  const applied = booleanValue(item.applied, "$.applied");
  if (applied) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      applied: true,
      selectionRevision: positiveWireId(
        item.selectionRevision,
        "$.selectionRevision",
      ),
      reason: null,
    };
  }
  if (item.selectionRevision !== null)
    fail("$.selectionRevision", "expected null");
  return {
    applied: false,
    selectionRevision: null,
    reason: enumValue(item.reason, "$.reason", skillMutationReasons),
  };
}

export function decodeSkillExportResult(value: unknown): SkillExportResult {
  const item = object(value, "$", ["exported", "fileName", "reason"]);
  const exported = booleanValue(item.exported, "$.exported");
  if (exported) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      exported: true,
      fileName: nonEmptyString(item.fileName, "$.fileName"),
      reason: null,
    };
  }
  if (item.fileName !== null) fail("$.fileName", "expected null");
  return {
    exported: false,
    fileName: null,
    reason: nonEmptyString(item.reason, "$.reason"),
  };
}
export function decodeSkillDetailResult(value: unknown): SkillDetailResult {
  const item = object(value, "$", [
    "available",
    "definition",
    "fileCount",
    "totalBytes",
    "reason",
  ]);
  const available = booleanValue(item.available, "$.available");
  if (available) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      available: true,
      definition: stringValue(item.definition, "$.definition"),
      fileCount: positiveNumber(item.fileCount, "$.fileCount"),
      totalBytes: positiveNumber(item.totalBytes, "$.totalBytes"),
      reason: null,
    };
  }
  if (item.definition !== null) fail("$.definition", "expected null");
  if (item.fileCount !== 0 || item.totalBytes !== 0)
    fail("$", "unavailable detail cannot expose file metadata");
  return {
    available: false,
    definition: null,
    fileCount: 0,
    totalBytes: 0,
    reason: nonEmptyString(item.reason, "$.reason"),
  };
}
function decodeSessionBlocker(
  item: Record<string, unknown>,
  reason: string | null,
  path = "$",
): { blockingTaskId?: string } {
  if (reason === "session_close_failed")
    return {
      blockingTaskId: positiveU64WireId(
        item.blockingTaskId,
        `${path}.blockingTaskId`,
      ),
    };
  if (item.blockingTaskId !== undefined)
    fail(`${path}.blockingTaskId`, "unexpected Session blocker");
  return {};
}
export function decodeHandoffSessions(value: unknown) {
  const item = object(value, "$", ["storeId", "sessions"]);
  const storeId = stringValue(item.storeId, "$.storeId");
  if (!/^[a-f0-9]{32}$/.test(storeId))
    fail("$.storeId", "invalid history identity");
  const sessions = arrayValue(item.sessions, "$.sessions", (value, path) => {
    const session = object(value, path, ["taskId", "preferred"]);
    return {
      taskId: positiveWireId(session.taskId, path + ".taskId"),
      preferred: booleanValue(session.preferred, path + ".preferred"),
    };
  });
  if (
    new Set(sessions.map((s) => s.taskId)).size !== sessions.length ||
    sessions.filter((s) => s.preferred).length > 1
  )
    fail("$.sessions", "ambiguous session association");
  return { storeId, sessions };
}
export function decodeHandoffReceipt(value: unknown) {
  const item = object(value, "$", ["taskId"]);
  return item.taskId === null ? null : positiveWireId(item.taskId, "$.taskId");
}
export function assertHandoffSaved(value: unknown) {
  if (object(value, "$", ["saved"]).saved !== true)
    fail("$.saved", "expected durable association");
}
export function decodeTaskCreateResult(value: unknown): TaskCreateResult {
  const existing =
    record(value, "$").existing === true &&
    record(value, "$").accepted === true;
  const item = object(value, "$", [
    "accepted",
    "taskId",
    "projectId",
    "bindingEpoch",
    "mcpAuthority",
    "reason",
    ...(existing ? ["existing"] : []),
    ...(record(value, "$").reason === "session_close_failed"
      ? ["blockingTaskId"]
      : []),
  ]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  if (accepted) {
    if (item.reason !== null) fail("$.reason", "expected null");
    decodeSessionBlocker(item, null);
    return {
      accepted: true,
      ...(existing ? { existing: true as const } : {}),
      projectId:
        item.projectId === null
          ? null
          : positiveWireId(item.projectId, "$.projectId"),
      taskId: positiveWireId(item.taskId, "$.taskId"),
      bindingEpoch: positiveWireId(item.bindingEpoch, "$.bindingEpoch"),
      mcpAuthority:
        item.mcpAuthority === null
          ? null
          : decodeTaskMcpAuthority(item.mcpAuthority, "$.mcpAuthority"),
      reason: null,
    };
  }
  if (
    item.projectId !== null ||
    item.taskId !== null ||
    item.bindingEpoch !== null ||
    item.mcpAuthority !== null
  )
    fail("$", "a rejected Task creation cannot expose identities");
  const reason = enumValue(item.reason, "$.reason", taskCreateReasons);
  return {
    accepted: false,
    projectId: null,
    taskId: null,
    bindingEpoch: null,
    mcpAuthority: null,
    reason,
    ...decodeSessionBlocker(item, reason),
  };
}
export function decodeTaskRunResult(
  value: unknown,
  expectedTaskId: string,
): TaskRunResult {
  const item = object(value, "$", ["accepted", "taskId", "runId", "reason"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (accepted) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      accepted: true,
      taskId,
      runId: positiveWireId(item.runId, "$.runId"),
      reason: null,
    };
  }
  if (item.runId !== null) fail("$.runId", "expected null");
  return {
    accepted: false,
    taskId,
    runId: null,
    reason: enumValue(item.reason, "$.reason", taskRunReasons),
  };
}
export function decodeTaskCompletionSeenResult(
  value: unknown,
  expectedTaskId: string,
  expectedRunId: string,
) {
  const item = object(value, "$", ["taskId", "runId", "marked"]);
  const taskId = positiveWireId(item.taskId, "$.taskId");
  const runId = positiveWireId(item.runId, "$.runId");
  if (taskId !== expectedTaskId || runId !== expectedRunId)
    fail("$", "completion receipt response identity mismatch");
  return {
    taskId,
    runId,
    marked: booleanValue(item.marked, "$.marked"),
  };
}
export function decodeSharedTaskActionResult(
  value: unknown,
  expectedTaskId: string,
) {
  const item = object(value, "$", ["taskId", "accepted"]);
  if (positiveWireId(item.taskId, "$.taskId") !== expectedTaskId)
    fail("$", "shared Task response identity mismatch");
  return booleanValue(item.accepted, "$.accepted");
}
export function decodeTaskApprovalModeResult(
  value: unknown,
  expectedTaskId: string,
): TaskApprovalModeResult {
  const item = object(value, "$", [
    "accepted",
    "taskId",
    "approvalRevision",
    "reason",
  ]);
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (booleanValue(item.accepted, "$.accepted")) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      accepted: true,
      taskId,
      approvalRevision: positiveWireId(
        item.approvalRevision,
        "$.approvalRevision",
      ),
      reason: null,
    };
  }
  if (item.approvalRevision !== null)
    fail("$.approvalRevision", "expected null");
  return {
    accepted: false,
    taskId,
    approvalRevision: null,
    reason: enumValue(item.reason, "$.reason", taskApprovalModeReasons),
  };
}
export function decodeTaskReasoningEffortResult(
  value: unknown,
  expectedTaskId: string,
): TaskReasoningEffortResult {
  const item = object(value, "$", ["accepted", "taskId", "reason"]);
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (booleanValue(item.accepted, "$.accepted")) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return { accepted: true, taskId, reason: null };
  }
  return {
    accepted: false,
    taskId,
    reason: enumValue(item.reason, "$.reason", taskModelSelectionReasons),
  };
}
export function decodeTaskModelSelectionResult(
  value: unknown,
  expectedTaskId: string,
): TaskModelSelectionResult {
  const item = object(value, "$", [
    "accepted",
    "taskId",
    "selectionRevision",
    "reason",
  ]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (accepted) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      accepted: true,
      taskId,
      selectionRevision: positiveU64WireId(
        item.selectionRevision,
        "$.selectionRevision",
      ),
      reason: null,
    };
  }
  if (item.selectionRevision !== null)
    fail("$.selectionRevision", "expected null");
  return {
    accepted: false,
    taskId,
    selectionRevision: null,
    reason: enumValue(item.reason, "$.reason", taskModelSelectionReasons),
  };
}
export function decodeTaskCompactResult(
  value: unknown,
  expectedTaskId: string,
): TaskCompactResult {
  const item = object(value, "$", [
    "accepted",
    "taskId",
    "operationId",
    "reason",
  ]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (accepted) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      accepted: true,
      taskId,
      operationId: positiveWireId(item.operationId, "$.operationId"),
      reason: null,
    };
  }
  if (item.operationId !== null) fail("$.operationId", "expected null");
  return {
    accepted: false,
    taskId,
    operationId: null,
    reason: enumValue(item.reason, "$.reason", taskCompactReasons),
  };
}
export function decodeTaskRestoreResult(
  value: unknown,
  expectedTaskId: string,
): TaskRestoreResult {
  const item = object(value, "$", [
    "accepted",
    "taskId",
    "attemptId",
    "reason",
    ...(record(value, "$").reason === "session_close_failed"
      ? ["blockingTaskId"]
      : []),
  ]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (accepted) {
    if (item.reason !== null) fail("$.reason", "expected null");
    decodeSessionBlocker(item, null);
    return {
      accepted: true,
      taskId,
      attemptId: positiveWireId(item.attemptId, "$.attemptId"),
      reason: null,
    };
  }
  if (item.attemptId !== null) fail("$.attemptId", "expected null");
  const reason = enumValue(item.reason, "$.reason", taskRestoreReasons);
  return {
    accepted: false,
    taskId,
    attemptId: null,
    reason,
    ...decodeSessionBlocker(item, reason),
  };
}
export function assertCompactCancelAccepted(
  value: unknown,
  taskId: string,
  operationId: string,
) {
  const item = object(value, "$", ["taskId", "operationId", "cancelRequested"]);
  if (
    positiveWireId(item.taskId, "$.taskId") !== taskId ||
    positiveWireId(item.operationId, "$.operationId") !== operationId ||
    booleanValue(item.cancelRequested, "$.cancelRequested") !== true
  )
    fail("$", "Compact cancel response mismatch");
}
export function decodeScheduledTaskMutationResult(
  value: unknown,
  expectedId?: string,
) {
  const item = object(value, "$", ["scheduledTaskId", "epoch", "accepted"]);
  if (!booleanValue(item.accepted, "$.accepted"))
    fail("$.accepted", "scheduled Task mutation must be accepted");
  const scheduledTaskId = positiveWireId(
    item.scheduledTaskId,
    "$.scheduledTaskId",
  );
  if (expectedId !== undefined && scheduledTaskId !== expectedId)
    fail("$.scheduledTaskId", "response identity mismatch");
  return {
    accepted: true as const,
    scheduledTaskId,
    epoch: positiveWireId(item.epoch, "$.epoch"),
  };
}
export function decodeScheduledTaskEnabledResult(
  value: unknown,
  expectedId: string,
) {
  const item = object(value, "$", ["scheduledTaskId", "epoch", "enabled"]);
  const scheduledTaskId = positiveWireId(
    item.scheduledTaskId,
    "$.scheduledTaskId",
  );
  if (scheduledTaskId !== expectedId)
    fail("$.scheduledTaskId", "response identity mismatch");
  const enabled = booleanValue(item.enabled, "$.enabled");
  return {
    scheduledTaskId,
    epoch: positiveWireId(item.epoch, "$.epoch"),
    enabled,
  };
}
export function decodeScheduledTaskRunResult(
  value: unknown,
  expectedId: string,
) {
  const item = object(value, "$", ["scheduledTaskId", "taskId", "accepted"]);
  if (!booleanValue(item.accepted, "$.accepted"))
    fail("$.accepted", "scheduled Task run must be accepted");
  const scheduledTaskId = positiveWireId(
    item.scheduledTaskId,
    "$.scheduledTaskId",
  );
  if (scheduledTaskId !== expectedId)
    fail("$.scheduledTaskId", "response identity mismatch");
  return {
    accepted: true as const,
    scheduledTaskId,
    taskId: positiveWireId(item.taskId, "$.taskId"),
  };
}
export function assertScheduledTaskDeleted(value: unknown, expectedId: string) {
  const item = object(value, "$", ["scheduledTaskId", "deleted"]);
  if (positiveWireId(item.scheduledTaskId, "$.scheduledTaskId") !== expectedId)
    fail("$.scheduledTaskId", "response identity mismatch");
  if (!booleanValue(item.deleted, "$.deleted"))
    fail("$.deleted", "expected deletion confirmation");
}
const persistenceRecoveryOutcomes = [
  "recovered",
  "stale_revision",
  "not_required",
  "unavailable",
  "failed",
  "outcome_unknown",
  "shutting_down",
  "readable",
] as const satisfies readonly PersistenceRecoveryOutcome[];
export function decodePersistenceRecoveryResult(value: unknown) {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", persistenceRecoveryOutcomes),
  };
}
export function decodeWorkspaceRemovalResult(
  value: unknown,
  expectedIdentity: string,
) {
  const item = object(value, "$", ["accepted", "workspaceId", "reason"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const workspaceId = positiveWireId(item.workspaceId, "$.workspaceId");
  if (workspaceId !== expectedIdentity)
    fail("$.workspaceId", "response identity mismatch");
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, "$.reason", [
          "workspace_unavailable",
          "workspace_changed",
          "workspace_removing",
          "task_close_failed",
          "capacity_reached",
        ] as const);
  if (accepted !== (reason === null))
    fail("$", "accepted and reason must agree");
  return { accepted, workspaceId, reason };
}

export function decodeProjectPinResult(
  value: unknown,
  expectedIdentity: string,
): ProjectPinResult {
  const item = object(value, "$", ["accepted", "workspaceId", "reason"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const workspaceId = positiveWireId(item.workspaceId, "$.workspaceId");
  if (workspaceId !== expectedIdentity)
    fail("$.workspaceId", "response identity mismatch");
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, "$.reason", [
          "workspace_unavailable",
          "workspace_changed",
          "workspace_removing",
          "capacity_reached",
        ] as const);
  if (accepted !== (reason === null))
    fail("$", "accepted and reason must agree");
  return { accepted, workspaceId, reason };
}

export function decodeCatalogRefreshResult<
  Identity extends "workspaceId" | "taskId",
>(
  value: unknown,
  identityName: Identity,
  expectedIdentity: string,
): CatalogRefreshResult<Identity> {
  const item = object(value, "$", ["accepted", identityName, "reason"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const identity = positiveWireId(item[identityName], `$.${identityName}`);
  if (identity !== expectedIdentity)
    fail(`$.${identityName}`, "response identity mismatch");
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, "$.reason", catalogRefreshReasons);
  if (accepted !== (reason === null))
    fail("$", "accepted and reason must agree");
  return {
    accepted,
    [identityName]: identity,
    reason,
  } as CatalogRefreshResult<Identity>;
}
export function decodeSkillCatalogRefreshResult(
  value: unknown,
): SkillCatalogRefreshResult {
  const item = object(value, "$", ["accepted", "reason"]);
  const accepted = booleanValue(item.accepted, "$.accepted");
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, "$.reason", catalogRefreshReasons);
  if (accepted !== (reason === null))
    fail("$", "accepted and reason must agree");
  return { accepted, reason };
}
export function assertCancelAccepted(
  value: unknown,
  taskId: string,
  runId: string,
) {
  const item = object(value, "$", ["taskId", "runId", "cancelRequested"]);
  if (
    positiveWireId(item.taskId, "$.taskId") !== taskId ||
    positiveWireId(item.runId, "$.runId") !== runId ||
    booleanValue(item.cancelRequested, "$.cancelRequested") !== true
  )
    fail("$", "cancel response mismatch");
}
export function assertUiResponseAccepted(
  value: unknown,
  taskId: string,
  runId: string,
  requestId: string,
) {
  const item = object(value, "$", ["taskId", "runId", "requestId", "answered"]);
  if (
    positiveWireId(item.taskId, "$.taskId") !== taskId ||
    positiveWireId(item.runId, "$.runId") !== runId ||
    positiveWireId(item.requestId, "$.requestId") !== requestId ||
    booleanValue(item.answered, "$.answered") !== true
  )
    fail("$", "UI response identity mismatch");
}
export function assertTaskFlag(
  value: unknown,
  taskId: string,
  flag: "renamed" | "deleting" | "retried" | "kept",
) {
  const item = object(value, "$", ["taskId", flag]);
  if (
    positiveWireId(item.taskId, "$.taskId") !== taskId ||
    booleanValue(item[flag], `$.${flag}`) !== true
  )
    fail("$", `${flag} response mismatch`);
}
export function assertTaskArchived(
  value: unknown,
  taskId: string,
  archived: boolean,
) {
  const item = object(value, "$", ["taskId", "archived"]);
  if (
    positiveWireId(item.taskId, "$.taskId") !== taskId ||
    booleanValue(item.archived, "$.archived") !== archived
  )
    fail("$", "archive response mismatch");
}
export function decodeAttachmentChooseResult(
  value: unknown,
): AttachmentChooseResult {
  const root = value as JsonObject;
  const status = enumValue(root?.status, "$.status", [
    "cancelled",
    "ready",
    "rejected",
  ] as const);
  if (status === "cancelled") {
    object(value, "$", ["status"]);
    return { status };
  }
  if (status === "rejected") {
    const item = object(value, "$", ["status", "reason"]);
    return {
      status,
      reason: enumValue(item.reason, "$.reason", [
        "unsupported_type",
        "file_too_large",
        "too_many_files",
        "staging_capacity",
        "read_failed",
        "file_changed",
        "shutting_down",
      ] as const),
    };
  }
  const item = object(value, "$", ["status", "attachments"]);
  const attachments = arrayValue(
    item.attachments,
    "$.attachments",
    (attachmentValue, path) => {
      const candidate = attachmentValue as JsonObject;
      const kind = enumValue(candidate?.kind, `${path}.kind`, [
        "file",
        "image",
      ] as const);
      const keys =
        kind === "image"
          ? ["token", "kind", "format", "displayName", "sizeBytes"]
          : ["token", "kind", "displayName", "sizeBytes"];
      const attachment = object(attachmentValue, path, keys);
      const token = stringValue(attachment.token, `${path}.token`);
      if (!/^[0-9a-f]{48}$/.test(token))
        fail(`${path}.token`, "invalid attachment token");
      const common = {
        token,
        displayName: nonEmptyString(
          attachment.displayName,
          `${path}.displayName`,
        ),
        sizeBytes: positiveWireId(attachment.sizeBytes, `${path}.sizeBytes`),
      };
      return kind === "image"
        ? {
            ...common,
            kind,
            format: enumValue(attachment.format, `${path}.format`, [
              "png",
              "jpeg",
              "webp",
            ] as const),
          }
        : { ...common, kind };
    },
  );
  if (attachments.length === 0)
    fail("$.attachments", "ready attachment result must not be empty");
  if (attachments.length > 8)
    fail("$.attachments", "ready attachment result exceeds the file limit");
  if (
    new Set(attachments.map((attachment) => attachment.token)).size !==
    attachments.length
  )
    fail("$.attachments", "attachment tokens must be unique");
  return { status, attachments };
}
export function decodeAttachmentReleaseResult(value: unknown) {
  const item = object(value, "$", ["released"]);
  return { released: booleanValue(item.released, "$.released") };
}
const globalInstructionsStates = [
  "ready",
  "absent",
  "too_large",
  "unreadable",
  "contains_credential",
  "unavailable",
] as const;
const globalInstructionsSaveOutcomes = [
  "saved",
  "conflict",
  "too_large",
  "invalid_text",
  "contains_credential",
  "write_failed",
  "unavailable",
] as const;

function instructionsRevision(value: unknown, path: string) {
  const revision = stringValue(value, path);
  if (revision !== "absent" && !/^[0-9a-f]{64}$/.test(revision))
    fail(path, "expected a file digest or absent");
  return revision;
}

export function decodeGlobalInstructions(
  value: unknown,
): GlobalInstructionsView {
  const item = object(value, "$", [
    "path",
    "state",
    "text",
    "revision",
    "byteLength",
    "reason",
    "limitBytes",
  ]);
  const state = enumValue(item.state, "$.state", globalInstructionsStates);
  const path = item.path === null ? null : stringValue(item.path, "$.path");
  if ((state === "unavailable") !== (path === null))
    fail("$.path", "only an unavailable home has no path");
  const text = item.text === null ? null : stringValue(item.text, "$.text");
  if ((state === "ready") !== (text !== null))
    fail("$.text", "text is present exactly when the file is ready");
  const revision =
    item.revision === null
      ? null
      : instructionsRevision(item.revision, "$.revision");
  if ((state === "ready" || state === "absent") !== (revision !== null))
    fail("$.revision", "only an editable file has a revision");
  if ((state === "absent") !== (revision === "absent"))
    fail("$.revision", "absent names exactly a missing file");
  const reason =
    item.reason === null
      ? null
      : enumValue(item.reason, "$.reason", instructionUnreadableReasons);
  if ((state === "unreadable") !== (reason !== null))
    fail("$.reason", "a reason is present exactly when unreadable");
  const byteLength =
    item.byteLength === null ? null : wireId(item.byteLength, "$.byteLength");
  if (state === "too_large" && byteLength === null)
    fail("$.byteLength", "a file too large to edit states its size");
  const limitBytes = item.limitBytes;
  if (
    typeof limitBytes !== "number" ||
    !Number.isSafeInteger(limitBytes) ||
    limitBytes <= 0
  )
    fail("$.limitBytes", "expected a positive byte limit");
  return { path, state, text, revision, byteLength, reason, limitBytes };
}

export function decodeGlobalInstructionsSaveResult(
  value: unknown,
): GlobalInstructionsSaveResult {
  const item = object(value, "$", ["outcome", "revision"]);
  const outcome = enumValue(
    item.outcome,
    "$.outcome",
    globalInstructionsSaveOutcomes,
  );
  const revision =
    item.revision === null
      ? null
      : instructionsRevision(item.revision, "$.revision");
  if ((outcome === "saved" || outcome === "conflict") !== (revision !== null))
    fail("$.revision", "a revision comes with a save or a conflict only");
  if (outcome === "saved" && revision === "absent")
    fail("$.revision", "a saved file exists");
  return { outcome, revision };
}

export function decodeAutomaticWorkspaceRootMutationResult(
  value: unknown,
): AutomaticWorkspaceRootMutationResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "applied",
      "cancelled",
    ] as const),
  };
}
export function decodeAttachmentReceiveResult(
  value: unknown,
): AttachmentReceiveResult {
  const root = value as JsonObject;
  if (
    root?.status === "rejected" &&
    (root.reason === "invalid_transfer" || root.reason === "stale_transfer")
  ) {
    object(value, "$", ["status", "reason"]);
    return { status: "rejected" as const, reason: root.reason };
  }
  const result = decodeAttachmentChooseResult(value);
  if (result.status === "cancelled")
    fail("$.status", "expected ready or rejected");
  return result;
}
export function decodeAttachmentReceiveAcceptance(value: unknown) {
  if ((value as JsonObject)?.status === "accepted") {
    object(value, "$", ["status"]);
    return { status: "accepted" as const };
  }
  const result = decodeAttachmentReceiveResult(value);
  if (result.status !== "rejected")
    fail("$.status", "expected accepted or rejected");
  return result;
}
export function decodeAttachmentAddResult(value: unknown): AttachmentAddResult {
  const root = value as JsonObject;
  if (
    root?.status === "rejected" &&
    [
      "invalid_transfer",
      "stale_transfer",
      "input_busy",
      "cleanup_failed",
    ].includes(root.reason as string)
  ) {
    const item = object(value, "$", ["status", "reason"]);
    return {
      status: "rejected",
      reason: enumValue(item.reason, "$.reason", [
        "invalid_transfer",
        "stale_transfer",
        "input_busy",
        "cleanup_failed",
      ] as const),
    };
  }
  return decodeAttachmentChooseResult(value);
}
export function decodeAttachmentAddBegin(
  value: unknown,
): AttachmentAddBeginResult {
  if ((value as JsonObject)?.status === "accepted") {
    object(value, "$", ["status"]);
    return { status: "accepted" };
  }
  return decodeAttachmentAddResult(value);
}
export function decodeAttachmentAddAcceptance(
  value: unknown,
): AttachmentAddAcceptance {
  const result = decodeAttachmentAddBegin(value);
  if (result.status === "ready")
    fail("$.status", "expected accepted, cancelled or rejected");
  return result;
}
export function decodeAttachmentCancelResult(
  value: unknown,
): AttachmentCancelResult {
  const status = enumValue((value as JsonObject)?.status, "$.status", [
    "cleaned",
    "cleanup_failed",
  ] as const);
  if (status === "cleanup_failed") {
    object(value, "$", ["status"]);
    return { status };
  }
  const item = object(value, "$", ["status", "released"]);
  return { status, released: booleanValue(item.released, "$.released") };
}
function inputSequence(value: unknown, path: string): number {
  const result = positiveNumber(value, path);
  if (result > 64) fail(path, "input sequence exceeds the Run limit");
  return result;
}
function decodeAdditionalInputs(
  value: unknown,
  path: string,
): AdditionalInputView[] {
  let previousId = 0n;
  let previousSequence = 0;
  const records = arrayValue(value, path, (raw, p) => {
    const quotes = optionalMessageQuotes(record(raw, p), p);
    const item = object(raw, p, [
      ...quotes.key,
      "id",
      "submission",
      "afterOutputCount",
      "transferredToRunId",
      "continuationReason",
      "operationId",
      "text",
      "redacted",
      "sequence",
      "adoptedTurn",
      "order",
      "state",
      ...(Object.hasOwn(record(raw, p), "retryAvailable")
        ? ["retryAvailable"]
        : []),
    ]);
    const id = positiveU64WireId(item.id, `${p}.id`);
    if (BigInt(id) <= previousId) fail(p, "input identities must increase");
    previousId = BigInt(id);
    const sequence =
      item.sequence === null
        ? null
        : inputSequence(item.sequence, `${p}.sequence`);
    if (sequence !== null) {
      if (sequence <= previousSequence)
        fail(p, "input sequences must increase");
      previousSequence = sequence;
    }
    const state = enumValue(item.state, `${p}.state`, [
      "pending",
      "adopted",
      "unadopted",
      "unknown",
      "continuing",
      "transferred",
    ] as const);
    const adoptedTurn =
      item.adoptedTurn === null
        ? null
        : positiveNumber(item.adoptedTurn, `${p}.adoptedTurn`);
    const order =
      item.order === null ? null : positiveU64WireId(item.order, `${p}.order`);
    if (
      (state === "adopted" ||
        state === "unadopted" ||
        state === "continuing" ||
        state === "transferred") &&
      sequence === null
    )
      fail(p, "a confirmed input requires its receipt");
    const transferredToRunId =
      item.transferredToRunId === null
        ? null
        : positiveU64WireId(item.transferredToRunId, `${p}.transferredToRunId`);
    if ((state === "transferred") !== (transferredToRunId !== null))
      fail(p, "a transferred input requires its target Run");
    const continuationReason =
      item.continuationReason === null
        ? null
        : enumValue(
            item.continuationReason,
            `${p}.continuationReason`,
            sendInputReasons,
          );
    if (continuationReason !== null && state !== "unadopted")
      fail(p, "only an unadopted input can have a continuation failure");
    if (
      Object.hasOwn(item, "retryAvailable") &&
      (item.retryAvailable !== true ||
        state !== "unadopted" ||
        continuationReason === null)
    )
      fail(p, "Resend requires a retired unadopted input");
    if (
      (adoptedTurn === null) !== (order === null) ||
      (adoptedTurn !== null &&
        (state !== "adopted" || adoptedTurn > 4294967295))
    )
      fail(p, "invalid adoption anchor");
    const afterOutputCount = nonNegativeNumber(
      item.afterOutputCount,
      `${p}.afterOutputCount`,
    );
    if (afterOutputCount > maxCommentarySegmentsPerRun + 1)
      fail(`${p}.afterOutputCount`, "input anchor exceeds the output capacity");
    return {
      ...(item.retryAvailable === true
        ? { retryAvailable: true as const }
        : {}),
      submission:
        item.submission === null
          ? null
          : decodeInputSubmission(item.submission, `${p}.submission`),
      id,
      afterOutputCount,
      operationId: inputOperationId(item.operationId, `${p}.operationId`),
      text: stringValue(item.text, `${p}.text`),
      ...quotes.field,
      redacted: booleanValue(item.redacted, `${p}.redacted`),
      sequence,
      state,
      adoptedTurn,
      order,
      transferredToRunId,
      continuationReason,
    };
  });
  if (records.length > 64) fail(path, "too many additional inputs");
  return records;
}
function decodeInputSubmission(value: unknown, path: string): InputSubmission {
  const item = object(value, path, [
    "operationId",
    "receivedAtUnixMs",
    "anchorRunId",
    "afterOutputCount",
    "presentationOrder",
  ]);
  const afterOutputCount = nonNegativeNumber(
    item.afterOutputCount,
    `${path}.afterOutputCount`,
  );
  if (afterOutputCount > 257) fail(path, "input anchor exceeds output limit");
  const receivedAtUnixMs =
    item.receivedAtUnixMs === null
      ? null
      : positiveU64WireId(item.receivedAtUnixMs, `${path}.receivedAtUnixMs`);
  if (receivedAtUnixMs !== null && BigInt(receivedAtUnixMs) > 8640000000000000n)
    fail(path, "expected displayable reception timestamp");
  return {
    presentationOrder:
      item.presentationOrder === null
        ? null
        : positiveU64WireId(
            item.presentationOrder,
            `${path}.presentationOrder`,
          ),
    operationId: inputOperationId(item.operationId, `${path}.operationId`),
    receivedAtUnixMs,
    anchorRunId:
      item.anchorRunId === null
        ? null
        : positiveU64WireId(item.anchorRunId, `${path}.anchorRunId`),
    afterOutputCount,
  };
}
function decodeInputSize(
  item: Record<string, unknown>,
  path: string,
  rejected: boolean,
) {
  if (!Object.hasOwn(item, "inputSize")) return {};
  if (!rejected) fail(path, "Unexpected input size");
  const size = object(item.inputSize, path + ".inputSize", [
    "measured",
    "limit",
  ]);
  const measured = positiveU64WireId(
    size.measured,
    path + ".inputSize.measured",
  );
  const limit = positiveU64WireId(size.limit, path + ".inputSize.limit");
  if (BigInt(measured) <= BigInt(limit))
    fail(path, "Input must exceed its limit");
  return { inputSize: { measured, limit } };
}

function decodeWaitingInputQueue(
  value: unknown,
  path: string,
  state: WaitingInputView["state"],
): WaitingInputQueue | null {
  if (value === null) return null;
  if (state !== "waiting") fail(path, "only a waiting input is queued");
  const item = object(value, path, ["phase", "insertBlocker", "insertNotice"]);
  const phase = enumValue(item.phase, `${path}.phase`, [
    "queued",
    "inserting",
    "starting",
  ] as const);
  const insertBlocker =
    item.insertBlocker === null
      ? null
      : enumValue(item.insertBlocker, `${path}.insertBlocker`, insertBlockers);
  const insertNotice =
    item.insertNotice === null
      ? null
      : enumValue(item.insertNotice, `${path}.insertNotice`, insertNotices);
  if (insertNotice !== null && phase !== "queued")
    fail(path, "only a queued input carries an insert notice");
  return { phase, insertBlocker, insertNotice };
}

/** `{ taskId, operationId, accepted, reason }` of `tasks.insertInput`. */
export function decodeInsertInputResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId: string,
): InsertInputResult {
  const item = object(value, "$", [
    "taskId",
    "operationId",
    "accepted",
    "reason",
  ]);
  const identity = queuedInputIdentity(
    item,
    expectedTaskId,
    expectedOperationId,
  );
  if (booleanValue(item.accepted, "$.accepted")) {
    if (item.reason !== null) fail("$", "an accepted insert has no reason");
    return { ...identity, accepted: true, reason: null };
  }
  return {
    ...identity,
    accepted: false,
    reason: enumValue(item.reason, "$.reason", [
      ...insertBlockers,
      "task_unavailable",
    ] as const),
  };
}

/** `{ taskId, operationId, accepted, reason }` of `tasks.interruptWithInput`. */
export function decodeInterruptInputResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId: string,
): InterruptInputResult {
  const item = object(value, "$", [
    "taskId",
    "operationId",
    "accepted",
    "reason",
  ]);
  const identity = queuedInputIdentity(
    item,
    expectedTaskId,
    expectedOperationId,
  );
  if (booleanValue(item.accepted, "$.accepted")) {
    if (item.reason !== null) fail("$", "an accepted request has no reason");
    return { ...identity, accepted: true, reason: null };
  }
  return {
    ...identity,
    accepted: false,
    reason: enumValue(item.reason, "$.reason", [
      ...insertBlockers,
      "run_changed",
      "history_unconfirmed",
      "task_unavailable",
    ] as const),
  };
}

/** `{ taskId, operationId, withdrawn, reason }` of `tasks.withdrawInput`. */
export function decodeWithdrawInputResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId: string,
): WithdrawInputResult {
  const item = object(value, "$", [
    "taskId",
    "operationId",
    "withdrawn",
    "reason",
  ]);
  const identity = queuedInputIdentity(
    item,
    expectedTaskId,
    expectedOperationId,
  );
  if (booleanValue(item.withdrawn, "$.withdrawn")) {
    if (item.reason !== null) fail("$", "a withdrawn input has no reason");
    return { ...identity, withdrawn: true, reason: null };
  }
  return {
    ...identity,
    withdrawn: false,
    reason: enumValue(item.reason, "$.reason", withdrawInputReasons),
  };
}

/** `{ taskId, operationId, stopped, reason }` of `tasks.stopInput`. */
export function decodeStopInputResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId: string,
): StopInputResult {
  const item = object(value, "$", [
    "taskId",
    "operationId",
    "stopped",
    "reason",
  ]);
  const identity = queuedInputIdentity(
    item,
    expectedTaskId,
    expectedOperationId,
  );
  if (booleanValue(item.stopped, "$.stopped")) {
    if (item.reason !== null) fail("$", "a stopped input has no reason");
    return { ...identity, stopped: true, reason: null };
  }
  return {
    ...identity,
    stopped: false,
    reason: enumValue(item.reason, "$.reason", stopInputReasons),
  };
}

export function decodeTurnStartAnswerResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId: string,
): TurnStartAnswerResult {
  const item = object(value, "$", [
    "taskId",
    "operationId",
    "answered",
    "reason",
  ]);
  const identity = queuedInputIdentity(
    item,
    expectedTaskId,
    expectedOperationId,
  );
  if (booleanValue(item.answered, "$.answered")) {
    if (item.reason !== null)
      fail("$.reason", "an answered question has no reason");
    return { ...identity, answered: true, reason: null };
  }
  if (item.reason !== "stale") fail("$.reason", "expected stale question");
  return { ...identity, answered: false, reason: "stale" };
}

/** `{ taskId, operationId, deleted, reason }` of `tasks.deleteInput`. */
export function decodeDeleteInputResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId: string,
): DeleteInputResult {
  const item = object(value, "$", [
    "taskId",
    "operationId",
    "deleted",
    "reason",
  ]);
  const identity = queuedInputIdentity(
    item,
    expectedTaskId,
    expectedOperationId,
  );
  if (booleanValue(item.deleted, "$.deleted")) {
    if (item.reason !== null) fail("$", "a deleted input has no reason");
    return { ...identity, deleted: true, reason: null };
  }
  return {
    ...identity,
    deleted: false,
    reason: enumValue(item.reason, "$.reason", deleteInputReasons),
  };
}

/** `{ outcome }` of `execution.restart`. */
export function decodeExecutionRestartResult(
  value: unknown,
): ExecutionRestartOutcome {
  const item = object(value, "$", ["outcome"]);
  return enumValue(item.outcome, "$.outcome", executionRestartOutcomes);
}

function queuedInputIdentity(
  item: Record<string, unknown>,
  expectedTaskId: string,
  expectedOperationId: string,
) {
  const taskId = positiveU64WireId(item.taskId, "$.taskId");
  const operationId = inputOperationId(item.operationId, "$.operationId");
  if (taskId !== expectedTaskId || operationId !== expectedOperationId)
    fail("$", "queued input identity mismatch");
  return { taskId, operationId };
}

export function decodeSendInputResult(
  value: unknown,
  expectedTaskId: string,
  expectedOperationId?: string,
  path = "$",
): SendInputResult {
  const item = object(value, path, [
    "taskId",
    "operationId",
    "outcome",
    "reason",
    ...(Object.hasOwn(record(value, path), "inputSize") ? ["inputSize"] : []),
  ]);
  const taskId = positiveU64WireId(item.taskId, `${path}.taskId`);
  const operationId = inputOperationId(item.operationId, `${path}.operationId`);
  if (
    taskId !== expectedTaskId ||
    (expectedOperationId !== undefined && operationId !== expectedOperationId)
  )
    fail(path, "input result identity mismatch");
  const outcome = enumValue(item.outcome, `${path}.outcome`, [
    "accepted",
    "rejected",
  ] as const);
  const size = decodeInputSize(
    item,
    path,
    outcome === "rejected" && item.reason === "combined_input_too_large",
  );
  if (outcome === "rejected")
    return {
      ...size,
      taskId,
      operationId,
      outcome,
      reason: enumValue(item.reason, `${path}.reason`, sendInputReasons),
    };
  if (item.reason !== null)
    fail(path, "accepted input cannot have a refusal reason");
  return { taskId, operationId, outcome, reason: null };
}

export function decodeTaskPinnedResult(
  value: unknown,
  expectedTaskId: string,
): TaskPinnedResult {
  const item = object(value, "$", ["applied", "taskId", "pinned", "reason"]);
  const applied = booleanValue(item.applied, "$.applied");
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (applied) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      applied,
      taskId,
      pinned: booleanValue(item.pinned, "$.pinned"),
      reason: null,
    };
  }
  if (item.pinned !== null) fail("$.pinned", "expected null");
  return {
    applied,
    taskId,
    pinned: null,
    reason: enumValue(item.reason, "$.reason", [
      "task_missing",
      "task_unavailable",
      "shutting_down",
    ] as const),
  };
}

export function decodeTaskProjectResult(
  value: unknown,
  expectedTaskId: string,
): TaskProjectResult {
  const item = object(value, "$", ["applied", "taskId", "projectId", "reason"]);
  const applied = booleanValue(item.applied, "$.applied");
  const taskId = positiveWireId(item.taskId, "$.taskId");
  if (taskId !== expectedTaskId) fail("$.taskId", "response identity mismatch");
  if (applied) {
    if (item.reason !== null) fail("$.reason", "expected null");
    return {
      applied,
      taskId,
      projectId:
        item.projectId === null
          ? null
          : positiveWireId(item.projectId, "$.projectId"),
      reason: null,
    };
  }
  if (item.projectId !== null) fail("$.projectId", "expected null");
  return {
    applied,
    taskId,
    projectId: null,
    reason: enumValue(item.reason, "$.reason", [
      "task_missing",
      "task_unavailable",
      "project_unavailable",
      "shutting_down",
    ] as const),
  };
}
