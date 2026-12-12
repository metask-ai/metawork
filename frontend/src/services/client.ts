import { MetaWorkError } from "../contracts/metawork-error.ts";
import type { Locale } from "../platform/local-preferences.ts";
import type {
  SkillReadScope,
  SkillReader,
  SkillImportTarget,
  SkillImportEffect,
} from "../contracts/contracts.ts";
import { PreviewImagePool } from "./preview-image-pool.ts";
import {
  decodeLegacyCredentials,
  type LegacyCredentials,
  type LegacyCredentialsAction,
} from "../contracts/legacy-credentials.ts";
import { FilePreviewLoader } from "./file-preview.ts";
import { object } from "../contracts/wire-codec.ts";
import {
  decodeFeedbackDescription,
  decodeFeedbackResult,
  decodeFeedbackStage,
  type FeedbackDescription,
  type FeedbackReport,
  type FeedbackResult,
} from "../contracts/feedback.ts";
import {
  decodeHostSettings,
  decodeSettingsResult,
  type HostSettings,
  type SettingsChange,
  type SettingsResult,
} from "../contracts/settings.ts";
import {
  decodeDraftImport,
  decodeDraftRead,
  decodeDraftsDescription,
  decodeDraftWrite,
  type DraftImportOutcome,
  type DraftRead,
  type DraftSlot,
  type DraftsDescription,
  type DraftValue,
  type DraftWriteOutcome,
  type WireHandoffRecord,
  type WireNewDraft,
} from "../contracts/drafts.ts";
import {
  decodeSkillScope,
  decodeRunProcessPage,
  decodeFileActionResult,
  decodeFileActionCancel,
  decodeSendInputResult,
  decodeTaskPinnedResult,
  decodeTaskProjectResult,
} from "../contracts/decode-contracts.ts";
import {
  commands,
  events,
  RENDERER_BRIDGE_CONTRACT_ID,
  RENDERER_BRIDGE_CONTRACT_REVISION,
} from "../contracts/commands.ts";
import type { NativeSdkJson, NativeSdkShortcutDetail } from "@native-sdk/cli";
import type {
  HostSignal,
  FileAction,
  FileActionState,
  RunProcessPage,
  ViewScope,
  McpHttpConnectionInput,
  McpHttpDraftHeader,
  McpSecretSlot,
  McpStdioConnectionInput,
  ApprovalMode,
  Protocol,
  NewTaskModelSelectionIntent,
  ScheduledTaskMutation,
  TaskRunInput,
  TaskWorkspaceIntent,
  UiResponsePayload,
  WorkspaceChoice,
  AttachmentThumbnailResult,
  FileDescriptionResult,
  FilePreview,
  FileTarget,
  FilePreviewLoadOptions,
  MediaTarget,
  FileChangeDiffResult,
  ModelMetadata,
  NotificationTextRegistration,
  InboxConversationPage,
  InboxTaskDetail,
  HandoffSource,
  HandoffCreate,
  InboxFileOpen,
  InboxSendResult,
  InboxPeople,
  ReasoningEffort,
} from "../contracts/contracts.ts";
import {
  assertCancelAccepted,
  assertCompactCancelAccepted,
  assertDisconnected,
  assertSignalAcknowledged,
  assertTaskArchived,
  assertTaskFlag,
  assertUiResponseAccepted,
  decodeAccountCommandResult,
  decodeUpdateCommandResult,
  decodeUpdateWebsiteResult,
  decodeInboxCommandResult,
  decodeInboxConversationPage,
  decodeInboxTaskDetail,
  decodeHandoffSessions,
  decodeHandoffReceipt,
  assertHandoffSaved,
  decodeInboxFileOpen,
  decodeInboxSendResult,
  decodeInboxPeople,
  decodeExecutionCommandResult,
  decodeReasoningEffortResult,
  decodeCatalogRefreshResult,
  decodeProjectPinResult,
  decodeWorkspaceRemovalResult,
  decodeSkillCatalogRefreshResult,
  decodeHostSignalEvent,
  decodeTaskOpenEvent,
  decodePingResponse,
  decodeRendererBridgeConnect,
  decodeRevisionNotification,
  decodeTaskCreateResult,
  decodeTaskCompactResult,
  decodeTaskRestoreResult,
  decodeTaskRunResult,
  decodeTaskCompletionSeenResult,
  decodeTaskModelSelectionResult,
  decodeTaskApprovalModeResult,
  decodeScheduledTaskMutationResult,
  decodeScheduledTaskEnabledResult,
  decodeScheduledTaskRunResult,
  decodePersistenceRecoveryResult,
  assertScheduledTaskDeleted,
  decodeWorkspaceChoice,
  decodeSkillImportPreview,
  decodeSkillMutationResult,
  decodeSkillEnablementResult,
  decodeSkillExportResult,
  decodeSkillDetailResult,
  decodeMcpMutationResult,
  decodeMcpCreateResult,
  decodeMcpRefreshResult,
  decodeMcpConfigurationApplyResult,
  decodeMcpConnectionTestResult,
  decodeMcpHttpDraftProbeResult,
  decodeMcpHttpDraftAddResult,
  decodeMcpAuthorizationResult,
  decodeMcpAuthorizationCancelResult,
  decodeFileChangeDiff,
  decodeAttachmentReleaseResult,
  decodeAttachmentAddBegin,
  decodeAttachmentAddAcceptance,
  decodeAttachmentAddResult,
  decodeAttachmentCancelResult,
  decodeAutomaticWorkspaceRootMutationResult,
  decodeGlobalInstructions,
  decodeGlobalInstructionsSaveResult,
  decodeExternalLinkOpenResult,
  decodeWorkspaceOpenResult,
} from "../contracts/decode-contracts.ts";
import { RendererBridgeContractError } from "../contracts/contract-error.ts";
import { ViewCache } from "./snapshot/view-cache.ts";
import { fetchAppSnapshot } from "./snapshot/snapshot-client.ts";
import { AttachmentAddOperation } from "./attachment-receive.ts";
export {
  RendererBridgeContractError,
  type RendererBridgeContractErrorCode,
} from "../contracts/contract-error.ts";
export type NativeBridge = NonNullable<typeof window.zero>;
const defaultCommandTimeoutMs = 10000;
// The state that says a file operation did what it was asked. Every other
// state is a refusal or a failure, which any operation may report.
const completedFileState: Record<FileAction | "register", FileActionState> = {
  open: "opened",
  reveal: "revealed",
  copy_path: "path_copied",
  check_current: "ready",
  save: "saved",
  check: "ready",
  register: "registered",
};
const completedFileStates = new Set(Object.values(completedFileState));
const saveOnlyFileStates = new Set<FileActionState>([
  "save_failed",
  "target_changed",
  "cleanup_failed",
]);
export class BridgeCommandTimeoutError extends MetaWorkError {
  readonly command: string;
  readonly timeoutMs: number;
  constructor(command: string, timeoutMs: number) {
    super(
      "BridgeCommandTimeoutError",
      `Native Host command timed out after ${timeoutMs} ms: ${command}`,
      Object.values(commands).some((known) => known === command),
    );
    this.name = "BridgeCommandTimeoutError";
    this.command = command;
    this.timeoutMs = timeoutMs;
  }
}
export type BridgeClientOptions = {
  bridge?: NativeBridge;
  commandTimeoutMs?: number;
};
const utf8 = new TextEncoder();
const utf8Decoder = new TextDecoder();
/** Bytes per staged part: escaped, the largest still fits one Bridge message. */
export const feedbackStageBytes = 128 * 1024;

/** UTF-8 parts no longer than `limit`, never splitting a character. */
export function utf8Parts(bytes: Uint8Array, limit = feedbackStageBytes) {
  const parts: Uint8Array[] = [];
  let start = 0;
  while (start < bytes.length) {
    let end = Math.min(bytes.length, start + limit);
    while (end < bytes.length && end > start && (bytes[end]! & 0xc0) === 0x80)
      end--;
    parts.push(bytes.subarray(start, end));
    start = end;
  }
  return parts;
}
export class BridgeClient {
  private readonly viewCache = new ViewCache();
  private readonly bridgeOverride?: NativeBridge;
  private readonly commandTimeoutMs: number;
  private attachmentConnection:
    | {
        generation: string;
        mode: "native_paths" | "file_bytes";
        maxChunkBytes: number;
      }
    | undefined;
  private nextReceiveBatch = 1n;
  private nextFileOperation = 1n;
  private nextRunProcessRequest = 1n;
  private nextInboxRequest = 1n;
  private nextFeedbackRequest = 1n;
  private nextDraftRequest = 1n;
  private readonly previewImages = new PreviewImagePool();
  private readonly previews = new FilePreviewLoader(
    (command, payload) => this.invoke(command, payload),
    () => this.attachmentConnection?.generation,
    this.previewImages,
  );
  constructor(options: BridgeClientOptions = {}) {
    this.bridgeOverride = options.bridge;
    this.commandTimeoutMs = options.commandTimeoutMs ?? defaultCommandTimeoutMs;
  }
  private bridge() {
    const bridge = this.bridgeOverride ?? window.zero;
    if (!bridge) throw new Error("Native Host bridge is unavailable");
    return bridge;
  }
  private invoke(
    command: string,
    payload: NativeSdkJson,
    timeoutMs = this.commandTimeoutMs,
  ) {
    const pending = this.bridge().invoke(command, payload);
    if (timeoutMs <= 0) return pending;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<never>((_, reject) => {
      timer = setTimeout(
        () => reject(new BridgeCommandTimeoutError(command, timeoutMs)),
        timeoutMs,
      );
    });
    return Promise.race([pending, timeout]).finally(() => {
      if (timer !== undefined) clearTimeout(timer);
    });
  }
  available() {
    return this.bridgeOverride !== undefined || window.zero !== undefined;
  }
  onShortcut(consume: (shortcut: NativeSdkShortcutDetail) => void) {
    return this.bridge().on("shortcut", consume);
  }
  onFileDrop(consume: (paths: string[]) => void) {
    if (this.attachmentConnection?.mode !== "native_paths") return () => {};
    return this.bridge().on("drop:files", ({ paths }) => consume(paths));
  }
  get attachmentInputMode() {
    return this.attachmentConnection?.mode;
  }
  onAppRevision(
    consume: (revision: string, securityEpoch: string) => void,
    reject: (error: unknown) => void,
  ) {
    return this.bridge().on<unknown>(events.app, (value) => {
      try {
        const notification = decodeRevisionNotification(value);
        if (notification.generation !== this.attachmentConnection?.generation)
          return;
        this.viewCache.observeSecurityEpoch(notification.securityEpoch);
        this.previews.observeSecurityEpoch(notification.securityEpoch);
        consume(notification.revision, notification.securityEpoch);
      } catch (error) {
        reject(error);
      }
    });
  }
  onHostSignal(
    consume: (signal: HostSignal) => void,
    reject: (error: unknown) => void,
  ) {
    return this.bridge().on<unknown>(events.hostSignal, (value) => {
      try {
        consume(decodeHostSignalEvent(value));
      } catch (error) {
        reject(error);
      }
    });
  }
  onTaskOpen(
    consume: (target: ReturnType<typeof decodeTaskOpenEvent>) => void,
    reject: (error: unknown) => void,
  ) {
    return this.bridge().on<unknown>(events.openTask, (value) => {
      try {
        consume(decodeTaskOpenEvent(value));
      } catch (error) {
        reject(error);
      }
    });
  }
  async connect() {
    this.previews.reset();
    this.viewCache.clear();
    const value = await this.invoke(commands.connect, {
      contractId: RENDERER_BRIDGE_CONTRACT_ID,
      contractRevision: RENDERER_BRIDGE_CONTRACT_REVISION,
    });
    let result: ReturnType<typeof decodeRendererBridgeConnect>;
    try {
      result = decodeRendererBridgeConnect(value);
    } catch (error) {
      throw new RendererBridgeContractError(
        "invalid_response",
        error instanceof Error ? error.message : String(error),
      );
    }
    if (!result.accepted)
      throw new RendererBridgeContractError(
        result.error,
        `Host requires ${result.contractId} revision ${result.contractRevision}`,
      );
    if (
      result.contractId !== RENDERER_BRIDGE_CONTRACT_ID ||
      result.contractRevision !== RENDERER_BRIDGE_CONTRACT_REVISION
    )
      throw new RendererBridgeContractError(
        "invalid_response",
        `Host accepted ${result.contractId} revision ${result.contractRevision}`,
      );
    this.attachmentConnection = {
      generation: result.generation,
      ...result.attachmentInput,
    };
    this.nextReceiveBatch = 1n;
    this.nextFileOperation = 1n;
    this.nextRunProcessRequest = 1n;
    return result.generation;
  }
  async disconnect(generation: string) {
    this.viewCache.clear();
    if (this.attachmentConnection?.generation === generation) {
      this.previews.reset();
      this.attachmentConnection = undefined;
    }
    assertDisconnected(
      await this.invoke(commands.disconnect, { generation }),
      generation,
    );
  }
  fetchSnapshot(scope: ViewScope) {
    return fetchAppSnapshot(
      (command, payload) => this.invoke(command, payload),
      scope,
      this.viewCache,
    );
  }
  async checkUpdates() {
    return decodeUpdateCommandResult(
      await this.invoke(commands.updatesCheck, {}),
    );
  }
  async openUpdateDownload(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.invoke(commands.updatesOpenDownload, { expectedVersion }),
    );
  }
  async prepareUpdateInstall(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.invoke(commands.updatesPrepareInstall, { expectedVersion }),
    );
  }
  async cancelUpdateInstall(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.invoke(commands.updatesCancelInstall, { expectedVersion }),
    );
  }
  async restartToInstallUpdate(expectedVersion: string) {
    return decodeUpdateCommandResult(
      await this.invoke(commands.updatesRestartToInstall, { expectedVersion }),
    );
  }
  async openUpdateWebsite() {
    return decodeUpdateWebsiteResult(
      await this.invoke(commands.updatesOpenWebsite, {}),
    );
  }
  /** The user's retry: every delay goes and MetaTeam is asked at once. */
  async retryInbox(binding: string) {
    return decodeInboxCommandResult(
      await this.invoke(commands.inboxRetry, { binding }),
    );
  }
  /**
   * The user saw this conversation through `upToId`. The Host decides
   * whether and when MetaTeam marks it read.
   */
  async markInboxRead(binding: string, peerId: string, upToId: string) {
    return decodeInboxCommandResult(
      await this.invoke(commands.inboxMarkRead, { binding, peerId, upToId }),
    );
  }
  /** Extends the conversation list with earlier conversations. */
  async loadEarlierInbox(binding: string) {
    return decodeInboxCommandResult(
      await this.invoke(commands.inboxLoadEarlier, { binding }),
    );
  }
  private inboxRequest() {
    const connection = this.attachmentConnection;
    if (!connection) throw new Error("Host connection is unavailable");
    if (this.nextInboxRequest > 18446744073709551615n)
      throw new Error("Inbox request identity exhausted");
    return {
      generation: connection.generation,
      requestId: String(this.nextInboxRequest++),
    };
  }
  /**
   * One page of a conversation from the Host's mirror: the newest messages,
   * the ones before `anchorId`, or what changed since `sinceRevision`.
   */
  async readInboxConversation(
    binding: string,
    peerId: string,
    page:
      | { kind: "latest" }
      | { kind: "before"; anchorId: string }
      | { kind: "changes"; sinceRevision: string },
  ): Promise<InboxConversationPage> {
    const { generation, requestId } = this.inboxRequest();
    const result = decodeInboxConversationPage(
      await this.invoke(commands.inboxReadConversation, {
        generation,
        binding,
        requestId,
        peerId,
        page: page.kind,
        anchorId: page.kind === "before" ? page.anchorId : null,
        sinceRevision: page.kind === "changes" ? page.sinceRevision : null,
      }),
    );
    if (
      result.binding !== binding ||
      result.requestId !== requestId ||
      result.peerId !== peerId
    )
      throw new RendererBridgeContractError(
        "invalid_response",
        "Inbox page identity mismatch",
      );
    return result;
  }
  /** The details of a task a message links to. */
  async readInboxTask(
    binding: string,
    taskId: string,
  ): Promise<InboxTaskDetail> {
    const { generation, requestId } = this.inboxRequest();
    const result = decodeInboxTaskDetail(
      await this.invoke(commands.inboxReadTask, {
        generation,
        binding,
        requestId,
        taskId,
      }),
    );
    if (result.binding !== binding || result.requestId !== requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Inbox task identity mismatch",
      );
    return result;
  }
  /**
   * Sends one message to a conversation: one in the list, a member of the
   * directory, or `me`. `requestKey` identifies the message to MetaTeam: a
   * retry of the same message passes the same key, so MetaTeam takes it at
   * most once.
   */
  async sendInboxMessage(
    binding: string,
    peerId: string,
    text: string,
    requestKey: string,
  ): Promise<InboxSendResult> {
    const { generation, requestId } = this.inboxRequest();
    const result = decodeInboxSendResult(
      await this.invoke(commands.inboxSend, {
        generation,
        binding,
        requestId,
        peerId,
        text,
        requestKey,
      }),
    );
    if (result.binding !== binding || result.requestId !== requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Inbox send identity mismatch",
      );
    return result;
  }
  /**
   * Uploads one report, or with `archive` asks where to save it as a zip.
   * An attached transcript is staged on the Host in bounded parts first, so
   * its size is limited by the Host, not by one Bridge message. A report
   * without a transcript also works before any App connection, which
   * is how a failed connection is reported.
   */
  async submitFeedback(
    report: FeedbackReport,
    delivery: "upload" | "archive" = "upload",
  ): Promise<FeedbackResult> {
    const generation = this.attachmentConnection?.generation;
    const requestId = String(this.nextFeedbackRequest++);
    const payload: Record<string, NativeSdkJson> = {
      requestId,
      delivery,
      kind: report.kind,
      description: report.description,
      key: report.key,
    };
    if (generation) payload.generation = generation;
    if (report.model) payload.model = report.model;
    if (report.diagnostics) payload.diagnostics = report.diagnostics;
    if (report.transcript !== undefined) {
      if (!generation) throw new Error("Host connection is unavailable");
      payload.transcriptBytes = await this.stageFeedback(
        generation,
        report.key,
        report.transcript,
      );
    }
    if (report.crash) payload.crash = true;
    if (report.automatic) payload.automatic = true;
    if (report.taskId) payload.taskId = report.taskId;
    if (report.runId) payload.runId = report.runId;
    const result = decodeFeedbackResult(
      await this.invoke(
        commands.feedbackSubmit,
        payload,
        delivery === "archive" ? 0 : 90000,
      ),
    );
    if (result.requestId !== requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Feedback identity mismatch",
      );
    return result;
  }
  private async stageFeedback(generation: string, key: string, text: string) {
    let offset = 0;
    for (const part of utf8Parts(utf8.encode(text))) {
      const staged = decodeFeedbackStage(
        await this.invoke(commands.feedbackStage, {
          generation,
          key,
          offset: String(offset),
          text: utf8Decoder.decode(part),
        }),
      );
      offset += part.length;
      if (staged !== String(offset))
        throw new RendererBridgeContractError(
          "invalid_response",
          "Feedback staging mismatch",
        );
    }
    return String(offset);
  }
  /**
   * The size of the previous launch's crash summary while no report has
   * taken it, and whether the logs a report carries hold detailed ones.
   */
  async describeFeedback(): Promise<FeedbackDescription> {
    return decodeFeedbackDescription(
      await this.invoke(commands.feedbackDescribe, {}),
    );
  }
  /** The settings the user decides, as the Host keeps them. */
  async describeSettings(): Promise<HostSettings> {
    return decodeHostSettings(await this.invoke(commands.settingsDescribe, {}));
  }
  /** Records one change; the reply carries the settings as recorded. */
  async updateSettings(change: SettingsChange): Promise<SettingsResult> {
    return decodeSettingsResult(
      await this.invoke(commands.settingsUpdate, { ...change }),
    );
  }
  /**
   * Transition T6: hands the Host the values an older release kept in this
   * WebView's storage. The Host fills only what the user has not decided.
   */
  async importLegacySettings(
    values: Partial<{
      displayLanguage: Locale;
      automaticErrorReports: boolean;
      modelSetupIntroduced: boolean;
    }>,
  ): Promise<SettingsResult> {
    return decodeSettingsResult(
      await this.invoke(commands.settingsImportLegacy, { ...values }),
    );
  }
  /**
   * Transition T4: the old credentials the identity migration left for the
   * user. `request` arranges their import at the next launch, `dismiss`
   * answers the one-time notice; both reply with the description.
   */
  async legacyCredentials(
    action: LegacyCredentialsAction,
  ): Promise<LegacyCredentials> {
    return decodeLegacyCredentials(
      await this.invoke(commands.identityLegacyCredentials, { action }),
    );
  }
  /** Which drafts the Host keeps for this history, and every handoff record. */
  async describeDrafts(): Promise<DraftsDescription> {
    return decodeDraftsDescription(
      await this.invoke(commands.draftsDescribe, {}),
    );
  }
  private draftRequest() {
    const connection = this.attachmentConnection;
    if (!connection) throw new Error("Host connection is unavailable");
    if (this.nextDraftRequest > 18446744073709551615n)
      throw new Error("Draft request identity exhausted");
    return {
      generation: connection.generation,
      requestId: String(this.nextDraftRequest++),
    };
  }
  async readDraft<S extends DraftSlot>(
    slot: S,
  ): Promise<DraftRead<DraftValue<S>>> {
    const { generation, requestId } = this.draftRequest();
    return decodeDraftRead(
      slot,
      await this.invoke(commands.draftsRead, { generation, requestId, slot }),
      requestId,
    );
  }
  /** Replaces one draft; null removes it. */
  async writeDraft<S extends DraftSlot>(
    slot: S,
    value: DraftValue<S> | null,
  ): Promise<DraftWriteOutcome> {
    const { generation, requestId } = this.draftRequest();
    return decodeDraftWrite(
      await this.invoke(commands.draftsWrite, {
        generation,
        requestId,
        slot,
        value: value as unknown as NativeSdkJson,
      }),
      requestId,
    );
  }
  /**
   * Transition: hands the Host the handoff drafts an older release kept in
   * this WebView. Each comes back by operation id; one left out did not
   * decode.
   */
  async importLegacyDrafts(
    items: {
      operationId: string;
      record: WireHandoffRecord;
      content: WireNewDraft | null;
    }[],
  ): Promise<Map<string, DraftImportOutcome>> {
    const { generation, requestId } = this.draftRequest();
    return decodeDraftImport(
      await this.invoke(commands.draftsImportLegacy, {
        generation,
        requestId,
        items: items as unknown as NativeSdkJson,
      }),
      requestId,
    );
  }
  /** The members a new conversation can start with; read on request only. */
  async listInboxPeople(binding: string): Promise<InboxPeople> {
    const { generation, requestId } = this.inboxRequest();
    const result = decodeInboxPeople(
      await this.invoke(commands.inboxListPeople, {
        generation,
        binding,
        requestId,
      }),
    );
    if (result.binding !== binding || result.requestId !== requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Inbox members identity mismatch",
      );
    return result;
  }
  /**
   * Opens a shared file's download in the system browser. The Host reads a
   * fresh download address and keeps it; only the outcome comes back.
   */
  async openInboxFile(binding: string, fileId: string): Promise<InboxFileOpen> {
    const { generation, requestId } = this.inboxRequest();
    const result = decodeInboxFileOpen(
      await this.invoke(commands.inboxOpenFile, {
        generation,
        binding,
        requestId,
        fileId,
      }),
    );
    if (result.binding !== binding || result.requestId !== requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Inbox file identity mismatch",
      );
    return result;
  }
  async openExternalLink(url: string) {
    return decodeExternalLinkOpenResult(
      await this.invoke(commands.openExternalLink, { url }),
    );
  }
  /**
   * Hands the Host the notification strings in the current language. Called
   * again on every language change; the Host replaces the whole table, and
   * refuses one that is missing a slot rather than showing a wordless banner.
   */
  async registerNotificationText(
    registration: NotificationTextRegistration & {
      locale?: Locale;
    },
  ): Promise<void> {
    await this.invoke(commands.registerNotificationText, { ...registration });
  }
  fileAction(
    target: FileTarget,
    action: FileAction,
    signal: AbortSignal,
  ): Promise<FileActionState> {
    return this.fileOperation(
      commands.fileAction,
      { target, action },
      action,
      signal,
    );
  }
  /** Records one applied change of a finished Run as an output. */
  registerOutput(
    taskId: string,
    runId: string,
    changeId: string,
    signal: AbortSignal,
  ): Promise<FileActionState> {
    return this.fileOperation(
      commands.registerOutput,
      { taskId, runId, changeId },
      "register",
      signal,
    );
  }
  private async fileOperation(
    command: string,
    request: Record<string, NativeSdkJson>,
    operation: FileAction | "register",
    signal: AbortSignal,
  ): Promise<FileActionState> {
    const connection = this.attachmentConnection;
    if (!connection) throw new Error("Host connection is unavailable");
    if (signal.aborted)
      throw new DOMException("File action cancelled", "AbortError");
    if (this.nextFileOperation > 18446744073709551615n)
      throw new Error("File operation identity exhausted");
    const key = {
      generation: connection.generation,
      operationId: String(this.nextFileOperation++),
    };
    const matches = (result: { generation: string; operationId: string }) => {
      if (
        result.generation !== key.generation ||
        result.operationId !== key.operationId
      )
        throw new RendererBridgeContractError(
          "invalid_response",
          "File operation identity mismatch",
        );
    };
    let cancelled = false;
    const cancel = () => {
      if (cancelled) return;
      cancelled = true;
      if (this.attachmentConnection?.generation !== key.generation) return;
      void this.invoke(commands.cancelFileAction, key)
        .then(decodeFileActionCancel)
        .then(matches)
        .catch(() => undefined);
    };
    signal.addEventListener("abort", cancel, { once: true });
    try {
      const result = decodeFileActionResult(
        await this.invoke(
          command,
          { ...key, ...request },
          operation === "save" || this.commandTimeoutMs <= 0
            ? 0
            : Math.max(35000, this.commandTimeoutMs),
        ),
      );
      matches(result);
      if (
        (signal.aborted && operation !== "save") ||
        this.attachmentConnection?.generation !== key.generation
      )
        throw new DOMException("File action cancelled", "AbortError");
      if (
        (completedFileStates.has(result.state) &&
          result.state !== completedFileState[operation]) ||
        (saveOnlyFileStates.has(result.state) && operation !== "save")
      )
        throw new RendererBridgeContractError(
          "invalid_response",
          "File action result mismatch",
        );
      return result.state;
    } catch (error) {
      cancel();
      throw error;
    } finally {
      signal.removeEventListener("abort", cancel);
    }
  }
  /**
   * One page of a Run's Tool records after `afterOrder`, ending at
   * `throughOrder` when given. The response must answer this connection and
   * request; the caller compares its security epoch.
   */
  async readRunProcess(
    taskId: string,
    runId: string,
    afterOrder: string,
    throughOrder?: string,
  ): Promise<RunProcessPage> {
    const connection = this.attachmentConnection;
    if (!connection) throw new Error("Host connection is unavailable");
    if (this.nextRunProcessRequest > 18446744073709551615n)
      throw new Error("Tool page request identity exhausted");
    const key = {
      generation: connection.generation,
      requestId: String(this.nextRunProcessRequest++),
    };
    const page = decodeRunProcessPage(
      await this.invoke(commands.readRunProcess, {
        ...key,
        taskId,
        runId,
        afterOrder,
        ...(throughOrder === undefined ? {} : { throughOrder }),
      }),
      afterOrder,
    );
    if (page.generation !== key.generation || page.requestId !== key.requestId)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Tool page identity mismatch",
      );
    return page;
  }
  previewFile(
    target: FileTarget,
    options?: FilePreviewLoadOptions,
  ): Promise<FilePreview> {
    return this.previews.load(target, options);
  }
  describeFile(
    target: FileTarget,
    options?: FilePreviewLoadOptions,
  ): Promise<FileDescriptionResult> {
    return this.previews.describe(target, options);
  }
  /// The viewer tier for a registered image, draft or sent.
  previewAttachment(
    target: MediaTarget,
    options?: FilePreviewLoadOptions,
  ): Promise<FilePreview> {
    return this.previews.loadAttachment(target, options);
  }
  /// The thumbnail tier for a registered image, draft or sent.
  attachmentThumbnail(
    target: MediaTarget,
    options?: FilePreviewLoadOptions,
  ): Promise<AttachmentThumbnailResult> {
    return this.previews.loadThumbnail(target, options);
  }
  async fileChangeDiff(
    taskId: string,
    runId: string,
    fileChangeId: string,
  ): Promise<FileChangeDiffResult> {
    return decodeFileChangeDiff(
      await this.invoke(commands.fileChangeDiff, {
        taskId,
        runId,
        fileChangeId,
      }),
    );
  }
  listWorkspaceDirectory(
    taskId: string,
    workspaceId: string,
    workspaceEpoch: string,
    path: string,
    options?: FilePreviewLoadOptions,
  ) {
    return this.previews.listDirectory(
      taskId,
      workspaceId,
      workspaceEpoch,
      path,
      options,
    );
  }
  async ping() {
    return decodePingResponse(
      await this.invoke(commands.ping, {
        source: "app-renderer",
      }),
    );
  }
  async acknowledgeSignal(sequence: number) {
    assertSignalAcknowledged(
      await this.invoke(commands.pingAck, { sequence }),
      sequence,
    );
  }
  async chooseWorkspace(): Promise<WorkspaceChoice> {
    // Native file dialogs are user-controlled modal interactions, not bounded
    // Host work. Their lifetime must not be confused with a wedged command.
    return decodeWorkspaceChoice(
      await this.bridge().invoke(commands.chooseWorkspace, {}),
    );
  }
  async addProject(): Promise<WorkspaceChoice> {
    return decodeWorkspaceChoice(
      await this.bridge().invoke(commands.addProject, {}),
    );
  }
  async setTaskPinned(taskId: string, pinned: boolean) {
    return decodeTaskPinnedResult(
      await this.invoke(commands.setTaskPinned, { taskId, pinned }),
      taskId,
    );
  }
  async setTaskProject(taskId: string, projectId: string | null) {
    return decodeTaskProjectResult(
      await this.invoke(commands.setTaskProject, { taskId, projectId }),
      taskId,
    );
  }
  async openWorkspace(workspaceId: string, expectedWorkspaceEpoch: string) {
    return decodeWorkspaceOpenResult(
      await this.invoke(commands.openWorkspace, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
    );
  }
  async removeWorkspace(workspaceId: string, expectedWorkspaceEpoch: string) {
    return decodeWorkspaceRemovalResult(
      await this.invoke(commands.removeWorkspace, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
      workspaceId,
    );
  }
  async removeProject(workspaceId: string, expectedWorkspaceEpoch: string) {
    return decodeWorkspaceRemovalResult(
      await this.invoke(commands.removeProject, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
      workspaceId,
    );
  }
  async setProjectPinned(
    workspaceId: string,
    expectedWorkspaceEpoch: string,
    pinned: boolean,
  ) {
    return decodeProjectPinResult(
      await this.invoke(commands.setProjectPinned, {
        workspaceId,
        expectedWorkspaceEpoch,
        pinned,
      }),
      workspaceId,
    );
  }
  async chooseAutomaticWorkspaceRoot(expectedGeneration: string) {
    // Native directory pickers are user-controlled modal interactions, so
    // their lifetime must not be mistaken for a wedged Host command.
    return decodeAutomaticWorkspaceRootMutationResult(
      await this.bridge().invoke(commands.chooseAutomaticWorkspaceRoot, {
        expectedGeneration,
      }),
    );
  }
  async resetAutomaticWorkspaceRoot(expectedGeneration: string) {
    return decodeAutomaticWorkspaceRootMutationResult(
      await this.invoke(commands.resetAutomaticWorkspaceRoot, {
        expectedGeneration,
      }),
    );
  }
  async retryAutomaticWorkspaceRoot(expectedGeneration: string) {
    return decodeAutomaticWorkspaceRootMutationResult(
      await this.invoke(commands.retryAutomaticWorkspaceRoot, {
        expectedGeneration,
      }),
    );
  }
  async readGlobalInstructions() {
    return decodeGlobalInstructions(
      await this.invoke(commands.readGlobalInstructions, {}),
    );
  }
  /** Replaces the global instructions file when it still has the revision
   * the editor loaded; an outside change answers `conflict`. */
  async saveGlobalInstructions(expectedRevision: string, text: string) {
    return decodeGlobalInstructionsSaveResult(
      await this.invoke(commands.saveGlobalInstructions, {
        expectedRevision,
        text,
      }),
    );
  }
  private skillImportTarget(target: SkillImportTarget) {
    return {
      kind: target.kind,
      workspaceId: target.kind === "project" ? target.workspaceId : null,
      expectedWorkspaceEpoch:
        target.kind === "project" ? target.workspaceEpoch : null,
      installId: target.kind === "reimport" ? target.installId : null,
    };
  }
  async chooseSkillImport(
    kind: "package" | "directory",
    target: SkillImportTarget,
  ) {
    return decodeSkillImportPreview(
      await this.bridge().invoke(commands.chooseSkillImport, {
        kind,
        target: this.skillImportTarget(target),
      }),
    );
  }
  async prepareSkillImport(
    previewId: string,
    preparationRevision: string,
    target: SkillImportTarget | null,
  ) {
    return decodeSkillImportPreview(
      await this.invoke(commands.prepareSkillImport, {
        previewId,
        preparationRevision,
        target: target === null ? null : this.skillImportTarget(target),
      }),
    );
  }
  async installSkill(
    previewId: string,
    preparationRevision: string,
    confirmation: SkillImportEffect,
  ) {
    return decodeSkillMutationResult(
      await this.invoke(commands.installSkill, {
        previewId,
        preparationRevision,
        confirmation,
      }),
    );
  }
  async reimportSkill(
    previewId: string,
    preparationRevision: string,
    confirmation: SkillImportEffect,
  ) {
    return decodeSkillMutationResult(
      await this.invoke(commands.reimportSkill, {
        previewId,
        preparationRevision,
        confirmation,
      }),
    );
  }
  async uninstallSkill(installId: string) {
    return decodeSkillMutationResult(
      await this.invoke(commands.uninstallSkill, { installId }),
    );
  }
  async uninstallExternalSkill(
    skillId: string,
    expectedCatalogRevision: string,
  ) {
    return decodeSkillMutationResult(
      await this.invoke(commands.uninstallExternalSkill, {
        skillId,
        expectedCatalogRevision,
      }),
    );
  }
  async retrySkillVerification(installId: string) {
    return decodeSkillMutationResult(
      await this.invoke(commands.retrySkill, { installId }),
    );
  }
  async exportSkill(installId: string) {
    return decodeSkillExportResult(
      await this.bridge().invoke(commands.exportSkill, { installId }),
    );
  }
  async skillDetail(installId: string) {
    return decodeSkillDetailResult(
      await this.invoke(commands.skillDetail, { installId }),
    );
  }
  async setSkillEnabled(
    target:
      | {
          scope: "personal";
        }
      | {
          scope: "project";
          workspaceId: string;
          expectedWorkspaceEpoch: string;
        },
    skillPolicyKey: string,
    state: "inherit" | "enabled" | "disabled",
    expectedCatalogRevision: string,
    expectedSelectionRevision: string,
  ) {
    return decodeSkillEnablementResult(
      await this.invoke(commands.setSkillEnabled, {
        scope: target.scope,
        workspaceId: target.scope === "project" ? target.workspaceId : null,
        expectedWorkspaceEpoch:
          target.scope === "project" ? target.expectedWorkspaceEpoch : null,
        skillPolicyKey,
        state,
        expectedCatalogRevision,
        expectedSelectionRevision,
      }),
    );
  }
  async cancelMcpInstallation(serverId: string, installationRevision: string) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpCancelInstallation, {
        serverId,
        installationRevision,
      }),
    );
  }

  async createMcpStdioServer(
    expectedDesiredGeneration: string,
    input: McpStdioConnectionInput,
  ) {
    return decodeMcpCreateResult(
      await this.invoke(commands.mcpCreateStdioServer, {
        expectedDesiredGeneration,
        ...input,
      }),
    );
  }
  async probeMcpHttpDraft(
    expectedDesiredGeneration: string,
    displayName: string,
    endpoint: string,
  ) {
    return decodeMcpHttpDraftProbeResult(
      await this.invoke(
        commands.mcpProbeHttpDraft,
        {
          expectedDesiredGeneration,
          displayName,
          endpoint,
        },
        0,
      ),
    );
  }

  async verifyAndAddMcpHttpDraft(
    expectedDesiredGeneration: string,
    displayName: string,
    endpoint: string,
    headers: McpHttpDraftHeader[],
  ) {
    return decodeMcpHttpDraftAddResult(
      await this.invoke(
        commands.mcpVerifyAndAddHttpDraft,
        { expectedDesiredGeneration, displayName, endpoint, headers },
        0,
      ),
    );
  }

  async createMcpHttpServer(
    expectedDesiredGeneration: string,
    input: McpHttpConnectionInput,
  ) {
    return decodeMcpCreateResult(
      await this.invoke(commands.mcpCreateHttpServer, {
        expectedDesiredGeneration,
        ...input,
      }),
    );
  }
  async updateMcpStdioConnection(
    expectedDesiredGeneration: string,
    serverId: string,
    input: McpStdioConnectionInput,
  ) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpUpdateStdioConnection, {
        expectedDesiredGeneration,
        serverId,
        ...input,
      }),
    );
  }
  async updateMcpHttpConnection(
    expectedDesiredGeneration: string,
    serverId: string,
    input: McpHttpConnectionInput,
  ) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpUpdateHttpConnection, {
        expectedDesiredGeneration,
        serverId,
        ...input,
      }),
    );
  }
  async renameMcpServer(
    expectedDesiredGeneration: string,
    serverId: string,
    displayName: string,
  ) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpRenameServer, {
        expectedDesiredGeneration,
        serverId,
        displayName,
      }),
    );
  }
  async setMcpServerEnabled(
    expectedDesiredGeneration: string,
    serverId: string,
    enabled: boolean,
  ) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpSetServerEnabled, {
        expectedDesiredGeneration,
        serverId,
        enabled,
      }),
    );
  }
  async approveMcpConnection(
    expectedDesiredGeneration: string,
    serverId: string,
  ) {
    return decodeMcpMutationResult(
      await this.bridge().invoke(commands.mcpApproveConnection, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
  async captureMcpSecret(
    expectedDesiredGeneration: string,
    serverId: string,
    slot: McpSecretSlot,
    secret: string,
  ) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpCaptureSecret, {
        expectedDesiredGeneration,
        serverId,
        slot,
        secret,
      }),
    );
  }
  async authorizeMcpOAuth(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpAuthorizationResult(
      await this.invoke(commands.mcpAuthorizeOAuth, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
  async cancelMcpAuthorization(operationId: string) {
    return decodeMcpAuthorizationCancelResult(
      await this.invoke(commands.mcpCancelAuthorization, { operationId }),
    );
  }
  async setMcpAllowedTools(
    expectedDesiredGeneration: string,
    serverId: string,
    toolNames: string[],
  ) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpSetAllowedTools, {
        expectedDesiredGeneration,
        serverId,
        toolNames,
      }),
    );
  }
  async removeMcpServer(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpMutationResult(
      await this.invoke(commands.mcpRemoveServer, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
  async refreshMcpCatalog() {
    return decodeMcpRefreshResult(
      await this.invoke(commands.mcpRefreshCatalog, {}),
    );
  }
  async applyMcpConfiguration(serverId?: string) {
    return decodeMcpConfigurationApplyResult(
      await this.invoke(
        commands.mcpApplyConfiguration,
        serverId === undefined ? {} : { serverId },
      ),
    );
  }
  async testMcpConnection(expectedDesiredGeneration: string, serverId: string) {
    return decodeMcpConnectionTestResult(
      await this.invoke(commands.mcpTestConnection, {
        expectedDesiredGeneration,
        serverId,
      }),
    );
  }
  async beginLogin() {
    return decodeAccountCommandResult(
      await this.invoke(commands.accountBeginLogin, {}),
    );
  }
  async cancelAccountOperation() {
    return decodeAccountCommandResult(
      await this.invoke(commands.accountCancelOperation, {}),
    );
  }
  async retryAccountRefresh() {
    return decodeAccountCommandResult(
      await this.invoke(commands.accountRetryRefresh, {}),
    );
  }
  async refreshAccountSummary() {
    return decodeAccountCommandResult(
      await this.invoke(commands.accountRefreshSummary, {}),
    );
  }
  async openAccountRecharge() {
    return decodeAccountCommandResult(
      await this.invoke(commands.accountOpenRecharge, {}),
    );
  }
  async refreshModelsCatalog() {
    return decodeExecutionCommandResult(
      await this.invoke(commands.modelsRefreshCatalog, {}),
    );
  }
  async setModelReasoningEffort(
    modelRef: { sourceId: string; modelId: string },
    reasoningEffort: ReasoningEffort,
  ) {
    return decodeReasoningEffortResult(
      await this.invoke(commands.modelsSetReasoningEffort, {
        modelRef,
        reasoningEffort,
      }),
    );
  }
  async resetModelsStore(expectedRevision: string) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.modelsResetStore, { expectedRevision }),
    );
  }
  async createCustomProvider(input: {
    displayName: string;
    protocol: Protocol;
    normalizedBaseUrl: string;
    apiKey: string;
    model?: { id: string; displayName?: string; metadata?: ModelMetadata };
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customProviderCreate, {
        displayName: input.displayName,
        protocol: input.protocol,
        normalizedBaseUrl: input.normalizedBaseUrl,
        apiKey: input.apiKey,
        ...(input.model ? { model: input.model } : {}),
      }),
    );
  }
  async createBuiltinProvider(input: {
    providerId: string;
    baseUrl: string;
    apiKey: string;
    model?: { id: string; displayName?: string; metadata?: ModelMetadata };
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.builtinProviderCreate, input),
    );
  }
  async updateBuiltinProviderBaseUrl(input: {
    providerId: string;
    expectedProviderRevision: string;
    baseUrl: string;
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.builtinProviderUpdateBaseUrl, input),
    );
  }
  async updateCustomProvider(input: {
    providerId: string;
    expectedProviderRevision: string;
    displayName: string;
    protocol: Protocol;
    normalizedBaseUrl: string;
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customProviderUpdate, input),
    );
  }
  async replaceCustomProviderCredential(
    providerId: string,
    expectedProviderRevision: string,
    apiKey: string,
  ) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customProviderReplaceCredential, {
        providerId,
        expectedProviderRevision,
        apiKey,
      }),
    );
  }
  async removeCustomProvider(
    providerId: string,
    expectedProviderRevision: string,
  ) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customProviderRemove, {
        providerId,
        expectedProviderRevision,
      }),
    );
  }
  async testCustomModel(
    sourceId: string,
    expectedProviderRevision: string,
    modelId: string,
    expectedSourceGeneration: string,
    expectedCatalogGeneration: string,
  ) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customModelTest, {
        model: { sourceId, modelId },
        expectedProviderRevision,
        expectedSourceGeneration,
        expectedCatalogGeneration,
      }),
    );
  }
  async addCustomModel(input: {
    providerId: string;
    expectedProviderRevision: string;
    expectedCatalogGeneration: string;
    model: {
      id: string;
      displayName?: string;
      metadata?: ModelMetadata;
    };
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customModelAdd, input),
    );
  }
  async replaceCustomModel(input: {
    selection: {
      sourceId: string;
      modelId: string;
    };
    expectedProviderRevision: string;
    expectedCatalogGeneration: string;
    replacement: {
      id: string;
      displayName?: string;
      metadata?: ModelMetadata;
    };
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customModelReplace, input),
    );
  }
  async removeCustomModel(input: {
    selection: {
      sourceId: string;
      modelId: string;
    };
    expectedProviderRevision: string;
    expectedCatalogGeneration: string;
  }) {
    return decodeExecutionCommandResult(
      await this.invoke(commands.customModelRemove, input),
    );
  }
  async logout() {
    return decodeAccountCommandResult(
      await this.invoke(commands.accountLogout, {}),
    );
  }
  async handoffSessions(binding: string, account: string, referenced: string) {
    return decodeHandoffSessions(
      await this.invoke(commands.taskHandoff, {
        action: "list",
        binding,
        account,
        referenced,
      }),
    );
  }
  async reconcileHandoff({ source, operationId, storeId }: HandoffCreate) {
    const { binding, account, referenced } = source;
    return decodeHandoffReceipt(
      await this.invoke(commands.taskHandoff, {
        action: "reconcile",
        binding,
        account,
        referenced,
        operationId,
        storeId,
      }),
    );
  }
  async changeHandoff(
    source: HandoffSource,
    storeId: string,
    action: "link" | "prefer" | "unlink",
    taskId: string,
  ) {
    assertHandoffSaved(
      await this.invoke(commands.taskHandoff, {
        ...source,
        storeId,
        action,
        taskId,
      }),
    );
  }

  async createTask(
    workspace: TaskWorkspaceIntent,
    modelSelection: NewTaskModelSelectionIntent,
    expectedSkillCatalogRevision: string | null,
    expectedSkillSelectionRevision: string | null,
    approvalMode: ApprovalMode,
    projectId: string | null,
    handoff?: HandoffCreate,
  ) {
    return decodeTaskCreateResult(
      await this.invoke(commands.createTask, {
        ...(handoff ? { handoff } : {}),
        workspace,
        projectId,
        modelSelection,
        expectedSkillCatalogRevision,
        expectedSkillSelectionRevision,
        approvalMode,
      }),
    );
  }
  async run(taskId: string, expectedBindingEpoch: string, input: TaskRunInput) {
    return decodeTaskRunResult(
      await this.invoke(commands.run, { taskId, expectedBindingEpoch, input }),
      taskId,
    );
  }
  async sendInput(operationId: string, taskId: string, input: TaskRunInput) {
    return decodeSendInputResult(
      await this.invoke(commands.sendInput, { operationId, taskId, input }),
      taskId,
      operationId,
    );
  }
  /**
   * Replaces one earlier message and reruns the conversation from it. The
   * text is Product's own record of that input as the user edited it: Core
   * stores a user message wrapped in the Host context block, so the message
   * at a conversation position is not what MetaWork sent, and the Renderer
   * never reads it back.
   */
  async editInput(
    operationId: string,
    taskId: string,
    runId: string,
    input: TaskRunInput,
  ) {
    return decodeSendInputResult(
      await this.invoke(commands.editInput, {
        operationId,
        taskId,
        runId,
        input,
      }),
      taskId,
      operationId,
    );
  }
  async retryInput(
    taskId: string,
    originalOperationId: string,
    operationId: string,
  ) {
    return decodeSendInputResult(
      await this.invoke(commands.retryInput, {
        taskId,
        originalOperationId,
        operationId,
      }),
      taskId,
    );
  }
  async discardInputRetry(taskId: string, originalOperationId: string) {
    const item = object(
      await this.invoke(commands.discardInputRetry, {
        taskId,
        originalOperationId,
      }),
      "$",
      ["discarded"],
    );
    if (typeof item.discarded !== "boolean")
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid input discard result",
      );
    return item.discarded;
  }
  async retrySessionClose(taskId: string, expectedBindingEpoch: string) {
    const item = object(
      await this.invoke(commands.retrySessionClose, {
        taskId,
        expectedBindingEpoch,
      }),
      "$",
      ["accepted"],
    );
    if (typeof item.accepted !== "boolean")
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid Session close retry result",
      );
    return item.accepted;
  }
  async stopTask(taskId: string) {
    const item = object(await this.invoke(commands.stop, { taskId }), "$", [
      "taskId",
      "stopRequested",
    ]);
    if (item.taskId !== taskId || item.stopRequested !== true)
      throw new RendererBridgeContractError(
        "invalid_response",
        "Invalid task stop result",
      );
  }
  createAttachmentAdd(recover: () => Promise<void>, remainingFiles?: number) {
    const connection = this.attachmentConnection;
    if (!connection) throw new Error("Attachment input is unavailable");
    if (this.nextReceiveBatch > 18446744073709551615n)
      throw new Error("Attachment batch identity exhausted");
    const key = {
      generation: connection.generation,
      batchId: String(this.nextReceiveBatch++),
    };
    return new AttachmentAddOperation(
      {
        begin: async (source) => {
          if (
            source.kind === "native_paths" &&
            connection.mode !== "native_paths"
          )
            throw new Error("Attachment source does not match the connection");
          return decodeAttachmentAddBegin(
            await this.bridge().invoke(commands.beginAttachmentAdd, {
              ...key,
              ...(remainingFiles === undefined ? {} : { remainingFiles }),
              source,
            }),
          );
        },
        append: async (fileIndex, offset, dataBase64) =>
          decodeAttachmentAddAcceptance(
            await this.invoke(commands.appendAttachmentAdd, {
              ...key,
              fileIndex,
              offset,
              dataBase64,
            }),
          ),
        finish: async () =>
          decodeAttachmentAddResult(
            await this.bridge().invoke(commands.finishAttachmentAdd, key),
          ),
        cancel: async () =>
          decodeAttachmentCancelResult(
            await this.invoke(commands.cancelAttachmentAdd, key),
          ),
        recover,
      },
      connection.maxChunkBytes,
    );
  }
  async releaseAttachment(token: string) {
    return decodeAttachmentReleaseResult(
      await this.invoke(commands.releaseAttachment, { token }),
    );
  }
  async setApprovalMode(
    taskId: string,
    targetMode: ApprovalMode,
    expectedBindingEpoch: string,
    expectedApprovalRevision: string,
  ) {
    return decodeTaskApprovalModeResult(
      await this.invoke(commands.setApprovalMode, {
        taskId,
        targetMode,
        expectedBindingEpoch,
        expectedApprovalRevision,
      }),
      taskId,
    );
  }
  async selectTaskModel(
    taskId: string,
    expectedSelectionRevision: string,
    targetModelRef: {
      sourceId: string;
      modelId: string;
    },
    expectedSourceGeneration: string,
    expectedCatalogGeneration: string,
  ) {
    return decodeTaskModelSelectionResult(
      await this.invoke(commands.selectTaskModel, {
        taskId,
        expectedSelectionRevision,
        targetModelRef,
        expectedSourceGeneration,
        expectedCatalogGeneration,
      }),
      taskId,
    );
  }
  async compact(taskId: string, expectedBindingEpoch: string) {
    return decodeTaskCompactResult(
      await this.invoke(commands.compact, { taskId, expectedBindingEpoch }),
      taskId,
    );
  }
  async restoreTask(taskId: string, expectedBindingEpoch: string) {
    return decodeTaskRestoreResult(
      await this.invoke(commands.restoreTask, { taskId, expectedBindingEpoch }),
      taskId,
    );
  }
  async cancelCompact(taskId: string, operationId: string) {
    assertCompactCancelAccepted(
      await this.invoke(commands.cancelCompact, { taskId, operationId }),
      taskId,
      operationId,
    );
  }
  private skillReads: Partial<Record<SkillReader, Promise<unknown>>> = {};
  readSkillScope(
    generation: string,
    securityEpoch: string,
    reader: SkillReader,
    scope: SkillReadScope | null,
  ) {
    // Release, switch and acquire in renderer order, including across async SDK invocations.
    const next = (this.skillReads[reader] ?? Promise.resolve()).then(
      async () => {
        if (this.attachmentConnection?.generation !== generation) return null;
        const result = await this.invoke(commands.readSkillScope, {
          generation,
          securityEpoch,
          reader,
          scope:
            scope?.kind === "project" ? "workspace" : (scope?.kind ?? "closed"),
          workspaceId: scope?.kind === "project" ? scope.workspaceId : null,
          expectedWorkspaceEpoch:
            scope?.kind === "project" ? scope.workspaceEpoch : null,
        });
        return scope ? decodeSkillScope(result, scope, reader) : null;
      },
    );
    this.skillReads[reader] = next.then(
      () => {},
      () => {},
    );
    return next;
  }
  async refreshWorkspaceSkillCatalog(
    workspaceId: string,
    expectedWorkspaceEpoch: string,
  ) {
    return decodeCatalogRefreshResult(
      await this.invoke(commands.refreshWorkspaceSkillCatalog, {
        workspaceId,
        expectedWorkspaceEpoch,
      }),
      "workspaceId",
      workspaceId,
    );
  }
  async refreshSkillCatalog() {
    return decodeSkillCatalogRefreshResult(
      await this.invoke(commands.refreshSkillCatalog, {}),
    );
  }
  async refreshTaskSkillCatalog(taskId: string, expectedBindingEpoch: string) {
    return decodeCatalogRefreshResult(
      await this.invoke(commands.refreshTaskSkillCatalog, {
        taskId,
        expectedBindingEpoch,
      }),
      "taskId",
      taskId,
    );
  }
  async cancel(taskId: string, runId: string) {
    assertCancelAccepted(
      await this.invoke(commands.cancel, { taskId, runId }),
      taskId,
      runId,
    );
  }
  async respondUi(
    taskId: string,
    runId: string,
    requestId: string,
    response: UiResponsePayload,
  ) {
    assertUiResponseAccepted(
      await this.invoke(commands.respondUi, {
        taskId,
        runId,
        requestId,
        ...response,
      }),
      taskId,
      runId,
      requestId,
    );
  }
  async renameTask(taskId: string, title: string) {
    assertTaskFlag(
      await this.invoke(commands.renameTask, { taskId, title }),
      taskId,
      "renamed",
    );
  }
  async setTaskArchived(taskId: string, archived: boolean) {
    assertTaskArchived(
      await this.invoke(commands.archiveTask, {
        taskId,
        archived,
      }),
      taskId,
      archived,
    );
  }
  async markTaskCompletionSeen(taskId: string, runId: string) {
    return decodeTaskCompletionSeenResult(
      await this.invoke(commands.markTaskCompletionSeen, { taskId, runId }),
      taskId,
      runId,
    );
  }
  async deleteTask(taskId: string) {
    assertTaskFlag(
      await this.invoke(commands.deleteTask, { taskId }),
      taskId,
      "deleting",
    );
  }
  async recoverTaskHistory(expectedRevision: string) {
    return decodePersistenceRecoveryResult(
      await this.invoke(commands.recoverTaskHistory, { expectedRevision }),
    );
  }
  async createScheduledTask(input: ScheduledTaskMutation) {
    return decodeScheduledTaskMutationResult(
      await this.invoke(commands.createScheduledTask, input),
    );
  }
  async updateScheduledTask(
    scheduledTaskId: string,
    expectedEpoch: string,
    input: ScheduledTaskMutation,
  ) {
    return decodeScheduledTaskMutationResult(
      await this.invoke(commands.updateScheduledTask, {
        scheduledTaskId,
        expectedEpoch,
        ...input,
      }),
      scheduledTaskId,
    );
  }
  async setScheduledTaskEnabled(
    scheduledTaskId: string,
    expectedEpoch: string,
    enabled: boolean,
  ) {
    return decodeScheduledTaskEnabledResult(
      await this.invoke(commands.setScheduledTaskEnabled, {
        scheduledTaskId,
        expectedEpoch,
        enabled,
      }),
      scheduledTaskId,
    );
  }
  async runScheduledTaskNow(scheduledTaskId: string, expectedEpoch: string) {
    return decodeScheduledTaskRunResult(
      await this.invoke(commands.runScheduledTaskNow, {
        scheduledTaskId,
        expectedEpoch,
      }),
      scheduledTaskId,
    );
  }
  async deleteScheduledTask(scheduledTaskId: string, expectedEpoch: string) {
    assertScheduledTaskDeleted(
      await this.invoke(commands.deleteScheduledTask, {
        scheduledTaskId,
        expectedEpoch,
      }),
      scheduledTaskId,
    );
  }
  async recoverScheduledTaskStore(expectedRevision: string) {
    return decodePersistenceRecoveryResult(
      await this.invoke(commands.recoverScheduledTaskStore, {
        expectedRevision,
      }),
    );
  }
}
