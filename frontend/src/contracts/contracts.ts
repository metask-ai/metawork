import type {
  ScheduledTasksPermissionPresentation,
  SeparateTaskPermissionPresentation,
  ScheduledTasksToolPresentation,
} from "./scheduled-tasks-tool.ts";
import type { KnowledgeToolPresentation } from "./knowledge-tool.ts";
import type { MemoryToolPresentation, RunMemory } from "./memory-tool.ts";
import type { MessageQuote } from "./message-quotes.ts";
import {
  approvalFailureReasons,
  type TaskApprovalResultWire,
  type InboxViewWire,
  type InboxConversationPageWire,
  type InboxTaskDetailWire,
  type InboxFileOpenWire,
  type InboxSendResultWire,
  type InboxPeopleWire,
} from "./generated-wire.ts";
/** The MetaTeam inbox: connection state, unread facts and conversations. */
export type InboxView = InboxViewWire;
export type InboxConversation = InboxView["conversations"][number];
export type InboxConversationPage = InboxConversationPageWire;
export type InboxMessage = InboxConversationPage["messages"][number];
export type InboxTaskDetail = InboxTaskDetailWire;
export type InboxTaskView = NonNullable<InboxTaskDetail["task"]>;
export type InboxFileView = NonNullable<InboxTaskDetail["file"]>;
export type InboxProjectView = NonNullable<InboxTaskDetail["project"]>;
export type InboxFileOpen = InboxFileOpenWire;
export type InboxSendResult = InboxSendResultWire;
export type InboxPeople = InboxPeopleWire;
export type InboxMember = InboxPeople["people"][number];
/** A message goes to an open conversation or to a member picked by username. */
export type InboxCommandOutcome = "accepted" | "rejected" | "unavailable";
/**
 * The system-notification strings the Host holds on our behalf. It raises the
 * banners but does not know the application language, so it keeps no copy of
 * this text: we hand it one already-translated string per slot and register
 * again whenever the language changes.
 *
 * The keys mirror `Slot` in `src/bridge/notification_text.zig` exactly, and
 * every one is required: the Host refuses a partial table rather than showing
 * a banner with no words, so a slot the Host adds without a message here is a
 * type error at the call site instead.
 */
export type NotificationTextRegistration = {
  scheduleCompleted: string;
  scheduleCompletedUnapproved: string;
  scheduleFailed: string;
  scheduleSkipped: string;
  scheduleModelUnavailable: string;
  scheduleNeedsAttention: string;
  runCompleted: string;
  runFailed: string;
  runNeedsApproval: string;
};
export { approvalFailureReasons };
export type AccountState =
  "checking" | "signed_out" | "authorizing" | "authenticated";
export type ModelsCatalogState =
  "needs_authentication" | "loading" | "ready" | "failed" | "unavailable";
export type NewTaskAdmissionReason =
  "none" | "shutting_down" | "workspace_unavailable";
export type NewTaskMetaskAdmission = "none" | "recovering" | "unreachable";
export type AccountErrorCode =
  | "none"
  | "invalid_state"
  | "operation_in_progress"
  | "oauth_bind_failed"
  | "oauth_browser_open_failed"
  | "oauth_callback_rejected"
  | "oauth_exchange_failed"
  | "user_cancelled"
  | "deadline_exceeded"
  | "token_refresh_failed"
  | "metask_unauthorized"
  | "metask_token_invalid"
  | "metask_rate_limited"
  | "metask_service_unavailable"
  | "metask_protocol_invalid"
  | "metask_platform_unsupported"
  | "credential_store_read_failed"
  | "credential_store_write_failed"
  | "credential_store_delete_failed"
  | "credential_store_read_locked"
  | "credential_store_write_locked"
  | "credential_store_delete_locked"
  | "credential_store_read_denied"
  | "credential_store_write_denied"
  | "credential_store_delete_denied"
  | "generation_mismatch"
  | "recovery_state_invalid"
  | "refresh_schedule_failed"
  | "local_resource_exhausted"
  | "account_operation_failed";
export type ExecutionCommandErrorCode =
  | "none"
  | "operation_in_progress"
  | "user_cancelled"
  | "generation_mismatch"
  | "no_models"
  | "local_resource_exhausted"
  | "credential_store_write_failed"
  | "custom_provider_invalid"
  | "custom_provider_not_found"
  | "custom_provider_capture_unavailable"
  | "custom_provider_persistence_unavailable"
  | "custom_model_test_unavailable";
export type Protocol =
  | "openai_responses"
  | "anthropic_messages"
  | "openai_chat_completions"
  | "gemini_native";
export const builtinProviderIds = [
  "deepseek",
  "kimi",
  "minimax",
  "glm",
  "hunyuan",
] as const;
export type BuiltinProviderId = (typeof builtinProviderIds)[number];
export type BuiltinProviderPresetView = {
  id: BuiltinProviderId;
  displayName: string;
  protocol: Protocol;
  defaultBaseUrl: string;
  apiKeyUrl: string;
  documentationUrl: string;
  modelIds: string[];
};
export const permissionProfiles = ["approval_required", "full_access"] as const;
export type PermissionProfile = (typeof permissionProfiles)[number];
export const approvalModes = ["manual", "auto_review", "full_access"] as const;
export type ApprovalMode = (typeof approvalModes)[number];
export type PermissionInteraction = "interactive" | "noninteractive";
export type CustomProviderState = "configuring" | "ready" | "disabled";
export type CustomModelTestStatus =
  "untested" | "testing" | "connected" | "failed";
export type CustomProviderCredentialStatus =
  "missing" | "ready" | "invalid" | "capture_unavailable";
export type ModelMetadataProvenance =
  "unknown" | "user_declared" | "provider_declared" | "runtime_verified";
export type CustomProviderView = {
  id: string;
  builtinProviderId: BuiltinProviderId | null;
  displayName: string;
  protocol: Protocol;
  normalizedBaseUrl: string;
  state: CustomProviderState;
  credentialStatus: CustomProviderCredentialStatus;
  enabled: boolean;
  models: {
    id: string;
    displayName: string;
    metadata: ModelMetadata;
    metadataProvenance: ModelMetadataProvenance;
    testStatus: CustomModelTestStatus;
    ready: boolean;
  }[];
  providerRevision: string;
  sourceGeneration: string;
  catalogGeneration: string;
};
export type ModelRef = {
  sourceId: string;
  modelId: string;
};
/** Server declarations only; null means unknown, not unsupported. */
export type ModelMetadata = {
  maxInputTokens: string | null;
  maxOutputTokens: string | null;
  capabilities: {
    textInput: boolean | null;
    audioInput: boolean | null;
    videoInput: boolean | null;
    output: {
      text: boolean | null;
      image: boolean | null;
      audio: boolean | null;
      video: boolean | null;
      embedding: boolean | null;
    };
    imageInput: boolean | null;
    pdfInput: boolean | null;
    batch: boolean | null;
    citations: boolean | null;
    codeExecution: boolean | null;
    structuredOutputs: boolean | null;
    thinking: {
      supported: boolean | null;
      adaptive: boolean | null;
      enabled: boolean | null;
    };
    effort: {
      supported: boolean | null;
      low: boolean | null;
      medium: boolean | null;
      high: boolean | null;
      max: boolean | null;
    };
    contextManagement: {
      supported: boolean | null;
      clearThinking20251015: boolean | null;
      clearToolUses20250919: boolean | null;
      compact20260112: boolean | null;
    };
  };
};
export const accountAttemptActions = [
  "begin_login",
  "cancel_operation",
  "retry_refresh",
  "refresh_summary",
  "logout",
] as const;
export const accountAttemptOutcomes = [
  "succeeded",
  "failed",
  "cancelled",
] as const;
/** The person's own latest command, under the receipt its acceptance gave. */
export type AccountAttempt = {
  id: string;
  action: (typeof accountAttemptActions)[number];
  /** Null while what it began is underway. */
  outcome: (typeof accountAttemptOutcomes)[number] | null;
  errorCode: AccountErrorCode;
  safeDiagnostic: string;
};
export type AccountView = {
  state: AccountState;
  /** What the person may do now; the interface offers nothing else. */
  actions: {
    cancel: boolean;
    retry: boolean;
    login: boolean;
    logout: boolean;
    clear: boolean;
  };
  /** A held or verified login waits out a failure to reach Metask. */
  unreachable: boolean;
  attempt: AccountAttempt | null;
  accountId: string;
  displayName: string;
  emailHint: string;
  phoneHint: string;
  errorCode: AccountErrorCode;
  safeDiagnostic: string;
  summary: {
    operation: "idle" | "refreshing";
    usageEligibility: "unknown" | "disabled" | "enabled";
    history: {
      availability: "unavailable" | "loading" | "ready" | "stale";
      startDate: string | null;
      endDate: string | null;
      days: Array<{
        date: string;
        inputTokens: string;
        outputTokens: string;
        cacheCreationTokens: string;
        cacheReadTokens: string;
        totalTokens: string;
        actualCostU: string;
      }>;
      syncedAt: string | null;
      errorCode: AccountErrorCode;
      safeDiagnostic: string;
    };
    /** The account's VIP level; null while the Host does not know it. */
    vipLevel: number | null;
  };
  /**
   * Names the picture the Host holds for the signed-in account, asked of the
   * thumbnail tier as an `accountAvatar` target; null shows the neutral one.
   * A new picture, or another account's, is a new value.
   */
  avatarRevision: string | null;
};
export type ModelsErrorCode =
  | "none"
  | "authorization_unavailable"
  | "persistence_unavailable"
  | "catalog_unavailable"
  | "account_suspended"
  | "catalog_invalid"
  | "catalog_too_large"
  | "no_models"
  | "operation_in_progress"
  | "local_resource_exhausted";
export const reasoningEfforts = [
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
] as const;
export type ReasoningEffort = (typeof reasoningEfforts)[number];
/** The efforts a Metask model offers, in catalog order, and the one its next Run uses. */
export type ReasoningEffortChoice = {
  efforts: ReasoningEffort[];
  selected: ReasoningEffort;
};
export type ReasoningEffortResult = {
  accepted: boolean;
  errorCode: "none" | "unavailable" | "read_failed" | "persistence_failed";
};
/**
 * Why the account may not use a Metask model yet: its VIP level is too low.
 * `minLevel` is the level that opens it, null when Metask names none.
 */
export type VipLock = { minLevel: number | null };
export type CatalogModelView = {
  id: string;
  displayName: string;
  metadata: ModelMetadata;
  metadataProvenance: ModelMetadataProvenance;
  reasoningEffort: ReasoningEffortChoice | null;
  /** Null when the account may use the model. */
  vipLock: VipLock | null;
};
export type ModelsView = {
  availability: ModelsCatalogState;
  /** `read_failed`: not read at start, and left as it was. */
  persistenceHealth:
    "ready" | "read_failed" | "outcome_unknown" | "unavailable";
  providers: {
    id: string;
    displayName: string;
    recommended: boolean;
    catalogState: ModelsCatalogState;
    principalRef: string;
    models: CatalogModelView[];
    catalogGeneration: string;
    sourceGeneration: string;
    errorCode: ModelsErrorCode;
    safeDiagnostic: string;
  }[];
  defaultSelection: ModelRef | null;
  defaultSelectionDisplayName: string | null;
  selectionRevision: string;
  operation: "idle" | "refreshing_catalog";
  errorCode: ModelsErrorCode;
  builtinProviderPresets: BuiltinProviderPresetView[];
  customProviders: CustomProviderView[];
};
export type NewTaskAdmissionView = {
  available: boolean;
  reason: NewTaskAdmissionReason;
  metask: NewTaskMetaskAdmission;
};
export type AccountCommandResult = {
  accepted: boolean;
  errorCode: AccountErrorCode;
  attemptId: string | null;
};
export type ExecutionCommandResult = {
  accepted: boolean;
  errorCode: ExecutionCommandErrorCode;
  attemptId: null;
};
/** The source an accepted provider create committed, as `customProviders[]` publishes it. */
export type CreatedProvider = Pick<
  CustomProviderView,
  "id" | "providerRevision" | "sourceGeneration" | "catalogGeneration"
>;
/**
 * A provider create's receipt: the source an accepted create committed (null
 * when refused), and the security epoch the Host answered in.
 */
export type ProviderCreateResult = ExecutionCommandResult & {
  provider: CreatedProvider | null;
  securityEpoch: string;
};
export type PresentationAnchor = {
  afterOutputCount: number;
  presentationOrder: string;
};
export type FileReferenceView = {
  id: string;
  title: string;
  displayPath: string;
};
/** A file the text of a reply may name by its display path. */
export type RunFileLink = FileReferenceView & {
  /** Where it is in the Workspace; empty when it cannot be opened by name. */
  path: string;
};
export type PreviewMediaType = "image/png" | "image/jpeg" | "image/webp";
export type WorkspaceDirectory = {
  state: "ready" | "busy" | "missing" | "restricted" | "error";
  entries: { name: string; kind: "file" | "directory" }[];
  truncated: boolean;
  redacted: boolean;
};

/// An original's size as it is shown, upright.
export type PreviewSourceSize = { width: number; height: number };
export type FilePreviewImage = {
  readonly id: string;
  readonly mediaType: PreviewMediaType;
  readonly width: number;
  readonly height: number;
  /// Set when this is the Host's fit of an original past the WebView limits:
  /// the original's own size. Null when it is the original.
  readonly original: PreviewSourceSize | null;
  readonly src: string;
  /** What `src` is of, where that is a blob URL its release revokes. */
  readonly bytes?: Blob | null;
  /** Of the content: the same content has the same one. */
  readonly version?: string;
  readonly securityEpoch: string;
  valid: () => boolean;
  /** Whether what it was checked under still holds, released or not. */
  current: () => boolean;
  subscribe: (changed: () => void) => () => void;
  beginDecode: (signal: AbortSignal) => Promise<() => void>;
};
/// A video or an audio file to be played from this window, at the address the
/// Host serves it from until its release.
export type FilePreviewPlayback = {
  readonly src: string;
  /** Of the content: the same content has the same one. */
  readonly version: string;
  valid: () => boolean;
  subscribe: (changed: () => void) => () => void;
};
/// The largest video or audio file the Host hands over.
export const maxPreviewPlaybackBytes = 64 * 1024 * 1024;
export const audioMediaTypes = [
  "audio/mpeg",
  "audio/wav",
  "audio/mp4",
  "audio/flac",
] as const;
/// The largest Office document the Host hands over.
export const maxPreviewDocumentBytes = 64 * 1024 * 1024;
export const documentFormats = {
  "application/vnd.openxmlformats-officedocument.wordprocessingml.document":
    "docx",
  "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
  "application/vnd.openxmlformats-officedocument.presentationml.presentation":
    "pptx",
} as const;
export type DocumentMediaType = keyof typeof documentFormats;
export type DocumentFormat = (typeof documentFormats)[DocumentMediaType];
/// An Office document held whole in this window until its release.
export type FilePreviewDocument = {
  readonly format: DocumentFormat;
  /** Null once released. */
  readonly bytes: Blob | null;
  /** Of the content: the same content has the same one. */
  readonly version: string;
  valid: () => boolean;
  subscribe: (changed: () => void) => () => void;
};
/// Why a file of a kind that could be shown is not.
export type FilePreviewReason =
  "capacity" | "image_limit" | "animated_image" | "document_limit";
// Host ceilings for the two media tiers. The viewer tier delivers an original
// within the WebView limits as it is, and a fit of one past them; past the
// derivation limits nothing is derived, so a chip whose original is larger
// offers no viewer entry at all instead of an entry that is certain to fail.
export const maxPreviewImageBytes = 10 * 1024 * 1024;
export const maxDerivedSourceBytes = 64 * 1024 * 1024;
export const maxDerivedSourceSide = 16384;
export const maxFittedImageSide = 4096;
export const maxFittedImagePixels = 8294400;
// The reduced tier: a Workspace image's thumbnail, and an attachment chip's
// smaller one, both whole in one answer.
export const maxReducedImageBytes = 384 * 1024;
export const maxReducedImageSide = 1024;
export type FilePreview = {
  image?: FilePreviewImage;
  video?: FilePreviewPlayback;
  audio?: FilePreviewPlayback;
  document?: FilePreviewDocument;
  state:
    "ready" | "missing" | "restricted" | "unsupported" | "changing" | "error";
  content: string;
  truncated: boolean;
  redacted: boolean;
  reason?: FilePreviewReason;
  release?: () => void;
};
export type FilePreviewResponse = Omit<
  FilePreview,
  "image" | "video" | "audio" | "document" | "state" | "reason" | "release"
> & {
  state: FilePreview["state"] | "busy" | "stale_security";
  reason?: FilePreviewReason;
  image?: HandedOver & {
    mediaType: PreviewMediaType;
    sizeBytes: number;
    width: number;
    height: number;
    original: PreviewSourceSize | null;
    securityEpoch: string;
  };
  video?: WholeDescriptor<"video/mp4">;
  audio?: WholeDescriptor<(typeof audioMediaTypes)[number]>;
  document?: WholeDescriptor<DocumentMediaType>;
};
type WholeDescriptor<MediaType extends string> = HandedOver & {
  mediaType: MediaType;
  sizeBytes: number;
  securityEpoch: string;
};
/// Where the content is loaded from. The same content has the same version.
type HandedOver = { address: string; version: string };
/// One Workspace file, in the shape its kind declares: a file a Run already
/// refers to, a delivered output, or a path in the Task's Workspace. The Host
/// alone decides which file that is; no kind carries an absolute path.
export type FileTarget =
  | {
      kind: "reference";
      taskId: string;
      runId: string;
      fileReferenceId: string;
    }
  | { kind: "output"; taskId: string; runId: string; outputId: string }
  | {
      kind: "workspace";
      taskId: string;
      workspaceId: string;
      workspaceEpoch: string;
      path: string;
    };
/// What one file is right now, by its content. `previewable` is whether the
/// Workspace preview of it shows anything; an image and audio always do, and a
/// video is played where it is.
export type FileDescription =
  | { kind: "image"; sizeBytes: string; width: number; height: number }
  | { kind: "video" | "audio"; sizeBytes: string }
  | { kind: "file"; sizeBytes: string; previewable: boolean };
export type FileDescriptionResult =
  | { state: "ready"; file: FileDescription }
  | {
      state: "missing" | "restricted" | "changing" | "error";
      file: null;
    };
/// The one identity a sent message has from acceptance through its Run: the
/// submission it was accepted with, or its Run when it had none.
export type MessageIdentity =
  { kind: "submission"; operationId: string } | { kind: "run"; runId: string };
/// A registered media target, in the shape its kind declares. A draft is owned
/// by the staged grant that issued its token; a sent image is owned by the
/// message it was accepted with, which is addressed by the Task, the message
/// and the position the transcript already shows.
export type MediaTarget =
  | { kind: "draftAttachment"; token: string }
  | {
      kind: "messageAttachment";
      taskId: string;
      message: MessageIdentity;
      index: number;
    };
/// The signed-in account's picture, by the revision the Account view named.
/// It has a thumbnail and no viewer.
export type AccountAvatarTarget = { kind: "accountAvatar"; revision: string };
/// What a thumbnail may be asked of: a Workspace file by any of its
/// identities, a registered attachment, or the account's picture.
export type ThumbnailTarget = FileTarget | MediaTarget | AccountAvatarTarget;
/// One answer per thumbnail: the derived image arrives whole, so this tier has
/// no grant, no chunk reader and nothing held between calls. A Workspace
/// image's is derived from its current content; an attachment chip's was
/// derived when it was staged and does not record the original's size.
export type MediaThumbnailResponse =
  | {
      state: "ready";
      thumbnail: {
        mediaType: "image/png" | "image/jpeg" | "image/webp";
        sizeBytes: number;
        width: number;
        height: number;
        source: PreviewSourceSize | null;
        securityEpoch: string;
        dataBase64: string;
      };
    }
  | { state: "unsupported"; reason?: "image_limit" | "animated_image" }
  | { state: "busy" | "missing" | "restricted" | "changing" | "error" };
export type MediaThumbnailResult =
  | {
      state: "ready";
      image: FilePreviewImage;
      /// The original's size, upright, when the Host knows it.
      source: PreviewSourceSize | null;
      release: () => void;
    }
  | { state: "unsupported"; reason?: "image_limit" | "animated_image" }
  | {
      state: "missing" | "restricted" | "changing" | "error" | "capacity";
    };
export type FilePreviewLoadOptions = {
  signal?: AbortSignal;
  priority?: "interactive" | "prefetch";
};
export type FileChangeView = {
  id: string;
  order: string;
  kind: "created" | "modified" | "deleted" | "moved";
  status: "applied" | "partial";
  displayPath: string;
  fromDisplayPath: string | null;
  beforeBytes: string;
  afterBytes: string;
  diffAvailable: boolean;
  diffComplete: boolean;
  redacted: boolean;
  outputRegistrationAdmitted?: true;
};
export type RunFileChanges = {
  observation: "collecting" | "complete" | "incomplete";
  changes: FileChangeView[];
};
/** What one Run changed, in a Task's list of them. Never empty. */
export type ListedFileChanges = { runId: string; changes: FileChangeView[] };
export type FileChangeCursor = { runId: string; order: string };
/** A page of a Task's file changes; `next` is where the next one goes on. */
export type FileChangesPage = {
  runs: ListedFileChanges[];
  next: FileChangeCursor | null;
};
export type FileChangeDiffResult =
  | {
      status: "ready";
      content: string;
      complete: boolean;
      redacted: boolean;
    }
  | {
      status: "unavailable";
      reason: "not_recorded" | "capacity" | "missing" | "corrupt";
      content: "";
    };
export type ToolPresentation =
  | {
      kind: "read";
      target: string;
      offset: string | null;
      limit: string | null;
    }
  | {
      kind: "write";
      target: string;
    }
  | {
      kind: "skill";
      target: string;
    }
  | {
      kind: "edit";
      target: string;
      lineChanges?: { added: number; removed: number };
    }
  | {
      kind: "glob";
      pattern: string;
      scope: string | null;
    }
  | {
      kind: "grep";
      pattern: string;
      scope: string | null;
      include: string | null;
    }
  | {
      kind: "bash_output";
      jobId: string;
      result: {
        status: "running" | "exited" | "killed";
        stdout: string;
        stderr: string;
        stdoutIncomplete: boolean;
        stderrIncomplete: boolean;
      } | null;
    }
  | {
      kind: "kill_shell";
      jobId: string;
    }
  | {
      kind: "web_search";
      query: string;
    }
  | {
      kind: "web_fetch";
      url: string;
      prompt: string | null;
      result: {
        url: string;
        bytes: string | null;
        content: string;
      } | null;
    }
  | ScheduledTasksToolPresentation
  | MemoryToolPresentation
  | KnowledgeToolPresentation;
export type ToolView = {
  afterOutputCount: number | null;
  bash: {
    command: string | null;
    description: string | null;
    result: {
      exitCode: number;
      stdout: string;
      stderr: string;
      stdoutIncomplete: boolean;
      stderrIncomplete: boolean;
    } | null;
  } | null;
  presentation: ToolPresentation | null;
  errorDetail: string | null;
  id: string;
  order: string;
  /** The name the model calls the tool by; an alias for a connector's. */
  name: string;
  /** A connector's own name for its tool; null when it was not recorded. */
  mcpToolName: string | null;
  /** The MCP namespace of the connector the call went to. */
  connectorNamespace: string | null;
  /** The answered request that let this call run, as `uiHistory` keeps it. */
  approvalRequestId: string | null;
  input: string;
  progress: string;
  content: string;
  state: "running" | "completed" | "failed";
  isError: boolean;
  elapsedMs: string;
  inputTruncated: boolean;
  progressTruncated: boolean;
  contentTruncated: boolean;
  redacted: boolean;
  /** Only on paged reads: this entry's text was left out to fit one response. */
  transportTruncated?: true;
  fileRefs: FileReferenceView[];
};
/** The task page's summary of a Run's Tool records; records are paged. */
export type RunToolLog = {
  count: string;
  revision: string;
};
export const processToolKinds = [
  "read",
  "write",
  "edit",
  "glob",
  "grep",
  "bash",
  "bash_output",
  "kill_shell",
  "web_search",
  "web_fetch",
  "view_image",
  "generate_image",
  "generate_video",
  "generate_audio",
  "deliver_file",
  "skill",
  "manage_mcp",
  "scheduled_tasks",
  "memory",
  "knowledge",
  "mcp",
  "other",
] as const;
export type ProcessToolKind = (typeof processToolKinds)[number];
/** A step as a process line names it. For `mcp` the target is the
 * connector's own name for the tool. */
export type ProcessStep = {
  order: string;
  kind: ProcessToolKind;
  target: string | null;
  connectorNamespace: string | null;
};
export type RunProcess = {
  revision: string;
  segments: {
    afterOutputCount: number;
    firstOrder: string;
    lastOrder: string;
    tools: Partial<Record<ProcessToolKind, number>>;
    /** What succeeded: files for `read`, `write` and `edit`, each counted
     * once, and calls for every other kind. */
    completed: Partial<Record<ProcessToolKind, number>>;
    /** The files the group changed, by the paths `fileChanges` shows; empty
     * when they are too many or cannot all be named. */
    changedFiles: { kind: "write" | "edit"; path: string }[];
    /** Its last call and how that ended; null when the group only thought. */
    lastTool: (ProcessStep & { state: ToolView["state"] }) | null;
    failed: number;
    unfinished: number;
    thinking: number;
    thinkingElapsedMs: string | null;
    runningCount: number;
    running: (ProcessStep & { startedAtMs: string | null }) | null;
  }[];
  thinkingLive?: {
    order: string;
    tail: string;
    startedAtMs: string | null;
  };
};
export type ThinkingView = {
  kind: "thinking";
  order: string;
  afterOutputCount: number;
  text: string;
  truncated: boolean;
  redacted: boolean;
  elapsedMs: string | null;
  transportTruncated?: true;
};
/**
 * Range pages only. `media` holds every Host-generated image and video;
 * `links` holds one reference per display path, newest first, and
 * `linksComplete` is false when some paths were left out.
 */
export type RunFileReferences = {
  links: RunFileLink[];
  linksComplete: boolean;
};
export type RunProcessPage = {
  generation: string;
  requestId: string;
  state: "ready" | "missing";
  securityEpoch: string;
  revision: string;
  total: string;
  entries: (ToolView | ThinkingView)[];
  nextAfterOrder: string | null;
};
export type RunPhase =
  | "queued"
  | "running"
  | "waiting_ui"
  | "stopping"
  | "completed"
  | "stopped"
  | "cancelled"
  | "interrupted"
  | "failed";
export type NonTerminalRunPhase = Extract<
  RunPhase,
  "queued" | "running" | "waiting_ui" | "stopping"
>;
export type TaskRunInput =
  | {
      kind: "text";
      text: string;
      /** What the message quotes; absent when it quotes nothing. */
      quotes?: MessageQuote[];
    }
  | {
      kind: "skill";
      skillId: string;
      catalogRevision: string;
      selectionRevision: string;
      argumentValues: string[];
      quotes?: MessageQuote[];
    }
  | {
      kind: "multimodal";
      text: string;
      attachmentTokens: string[];
      /** The Skill the user selected for this message (#201). */
      skill: TaskRunSkillSelection | null;
      quotes?: MessageQuote[];
    };
/** An exact Skill selection without arguments; the message text is the user's. */
export type TaskRunSkillSelection = {
  skillId: string;
  catalogRevision: string;
  selectionRevision: string;
};
export type AttachmentDescriptor =
  | {
      token: string;
      kind: "image";
      format: "png" | "jpeg" | "webp";
      displayName: string;
      sizeBytes: string;
    }
  | {
      token: string;
      kind: "file";
      displayName: string;
      sizeBytes: string;
    };
export type AttachmentChooseResult =
  | {
      status: "cancelled";
    }
  | {
      status: "ready";
      attachments: AttachmentDescriptor[];
    }
  | {
      status: "rejected";
      reason:
        | "unsupported_type"
        | "file_too_large"
        | "too_many_files"
        | "staging_capacity"
        | "read_failed"
        | "file_changed"
        | "shutting_down";
    };
export type AttachmentAddResult =
  | AttachmentChooseResult
  | {
      status: "rejected";
      reason:
        "invalid_transfer" | "stale_transfer" | "input_busy" | "cleanup_failed";
    };
export type AttachmentAddAcceptance =
  | {
      status: "accepted";
    }
  | Exclude<
      AttachmentAddResult,
      {
        status: "ready";
      }
    >;
export type AttachmentAddBeginResult =
  | AttachmentAddResult
  | {
      status: "accepted";
    };
export type AttachmentCancelResult =
  | {
      status: "cleaned";
      released: boolean;
    }
  | {
      status: "cleanup_failed";
    };
export type AttachmentReceiveResult =
  | AttachmentChooseResult
  | {
      status: "rejected";
      reason: "invalid_transfer" | "stale_transfer";
    };
export type ScheduledTaskCalendarFrequency =
  "hourly" | "daily" | "weekly" | "monthly" | "yearly";
export type ScheduledTaskRecurrence =
  | {
      kind: "calendar";
      startAtUnixSeconds: string;
      timezone: string;
      frequency: ScheduledTaskCalendarFrequency;
      days?: number[];
    }
  | {
      kind: "once";
      atUnixSeconds: string;
    }
  | {
      kind: "interval";
      startAtUnixSeconds: string;
      everySeconds: string;
    };
type ScheduledTaskCalendar = Extract<
  ScheduledTaskRecurrence,
  { kind: "calendar" }
>;
type ScheduledTaskRecurrenceView =
  | (ScheduledTaskCalendar & { localTime: string })
  | Exclude<ScheduledTaskRecurrence, { kind: "calendar" }>;
type ScheduledTaskLocalRecurrence = Omit<
  ScheduledTaskCalendar,
  "startAtUnixSeconds"
> & { localTime: string };
export type ScheduledTaskBinding = {
  modelRef: ModelRef;
  sourceGeneration: string;
  protocol: Protocol;
  /** The effort the plan's next run uses; null when the model offers none. */
  reasoningEffort: ReasoningEffort | null;
};
export type ScheduledTaskStoredBinding = {
  status: "bound";
} & ScheduledTaskBinding;
/** What the Host judges the binding allows now; published, never stored. */
export type ScheduledTaskAdmission =
  | "runnable"
  | "waiting"
  | "signed_out"
  | "other_account"
  | "model_unavailable"
  | "source_changed";
export type ScheduledTaskView = {
  id: string;
  epoch: string;
  title: string;
  titleRedacted: boolean;
  /** The plan's approval mode, applied to each run's Task. */
  approvalMode: ApprovalMode;
  enabled: boolean;
  health: "ready" | "paused" | "needs_attention" | "completed";
  failureReason:
    | "previous_task_running"
    | "execution_changed"
    | "workspace_unavailable"
    | "capacity_reached"
    | "shutting_down"
    | "task_start_failed"
    | "timer_unavailable"
    | "persistence_failed"
    | "host_interrupted"
    | "permission_required"
    | null;
  admission: ScheduledTaskAdmission;
  binding: ScheduledTaskStoredBinding;
  input: {
    kind: "text";
    text: string;
    redacted: boolean;
  };
  recurrence: ScheduledTaskRecurrenceView;
  nextRunAtUnixSeconds: string | null;
  occurrences: Array<{
    plannedAtUnixSeconds: string;
    triggeredAtUnixSeconds: string;
    source: "timer" | "manual";
    result: "claimed" | "submitted" | "skipped" | "rejected";
    taskId: string | null;
    reason: ScheduledTaskView["failureReason"];
    taskOutcome:
      | "completed"
      | "stopped"
      | "cancelled"
      | "interrupted"
      | "failed"
      | "dependency_contract_failure"
      | "unavailable"
      | null;
    /** Why the Task Run ended, by the Task's own cause names. */
    taskCause: RunCause | null;
    /** A step of the run was denied because nobody approved it in time. */
    unapprovedSteps: boolean;
    /** The run is going, and an approval request of it waits on the user. */
    awaitingApproval: boolean;
  }>;
};
export type ScheduledTaskMutation = {
  title: string;
  modelSelection: NewTaskModelSelectionIntent | null;
  /** The effort picked in the form; null when none was. */
  reasoningEffort: ReasoningEffort | null;
  approvalMode: ApprovalMode;
  input: { kind: "text"; text: string };
  recurrence: ScheduledTaskRecurrence | ScheduledTaskLocalRecurrence;
};
export type RunInputView =
  | {
      kind: "text";
      text: string;
      /** What the message quotes; absent when it quotes nothing. */
      quotes?: readonly MessageQuote[];
      redacted: boolean;
    }
  | {
      kind: "skill";
      skillId: string;
      catalogRevision: string;
      invocationName: string;
      displayName: string;
      argumentValues: string[];
      quotes?: readonly MessageQuote[];
      redacted: boolean;
    }
  | {
      kind: "multimodal";
      text: string | null;
      attachments: Array<
        | {
            kind: "image";
            format: "png" | "jpeg" | "webp";
            displayName: string;
            canReference?: true;
            referenced?: true;
            sizeBytes: string;
            /// Whether the Host still has media to serve for this chip. False
            /// for an image sent before its identity was recorded, so that
            /// chip keeps the metadata form it has always had.
            media: boolean;
            redacted: boolean;
          }
        | {
            kind: "file";
            displayName: string;
            canReference?: true;
            referenced?: true;
            sizeBytes: string;
            redacted: boolean;
          }
      >;
      /** The Skill selected for this message, as it executed. */
      skill: RunInputSkillView | null;
      quotes?: readonly MessageQuote[];
      redacted: boolean;
    }
  | {
      /** The Run sent a failed turn's request again: it holds no message. */
      kind: "retry";
    }
  | {
      /** The Run went on toward the Task's goal by itself: nor does this. */
      kind: "goal";
    };
/** An input the user sent. */
export type SentInputView = Exclude<RunInputView, { kind: "goal" }>;
export type RunInputSkillView = {
  skillId: string;
  catalogRevision: string;
  invocationName: string;
  displayName: string;
};
export const runCauses = [
  "user_cancel",
  "approval_mode_change",
  "account_logout",
  "edit_and_rerun",
  "timeout",
  "session_close",
  "app_shutdown",
  "event_pipeline_failure",
  "event_payload_too_large",
  "queue_capacity_failure",
  "ui_pipeline_failure",
  "permission_required",
  "agent_failure",
  "provider_failure",
  "tool_failure",
  "environment_unavailable",
  "image_input_unsupported",
  "dependency_contract_failure",
  "stale_catalog",
  "skill_not_found",
  "invalid_skill_arguments",
  "skill_policy_violation",
  "skill_unavailable",
  "conversation_too_large",
  "checkpoint_item_too_large",
  "admission_budget_unknown",
  "max_turns",
  "resource_limit",
] as const;
export type RunCause = (typeof runCauses)[number];
export type RunOutcome =
  | "completed"
  | "stopped"
  | "cancelled"
  | "interrupted"
  | "failed"
  | "dependency_contract_failure";
export const modelErrorCategories = [
  "authentication",
  "permission",
  "payment_required",
  "not_found",
  "invalid_request",
  "context_window",
  "rate_limited",
  "overloaded",
  "server_error",
  "timeout",
  "connection",
  "stream_interrupted",
  "output_limit",
  "unexpected_html",
  "unknown",
] as const;
export const runGuidances = [
  "account_settings",
  "model_settings",
  "recharge",
  "membership",
  "review_context",
  "revise_instruction",
  "wait",
  "review_changes",
  "review_permissions",
  "review_image_input",
  "compact_conversation",
  "review_connector",
  "review_workspace",
  "check_network",
  "check_network_and_endpoint",
  "none",
] as const;
export const runProviderReasons = [
  "metask_insufficient_balance",
  "metask_account_suspended",
  "metask_vip_level_required",
  "metask_concurrency_limited",
] as const;
/** Why a Run ended and the one place that can fix it, if any. */
export type RunFeedback = {
  guidance: (typeof runGuidances)[number];
  reason: (typeof runProviderReasons)[number] | null;
  retryUnsent?: true;
  collapseDetails?: true;
};
/** Why the execution process that took a Run's turn went (#701). */
export const executionLosses = ["resource_exhaustion", "unexpected"] as const;
export type ExecutionLoss = (typeof executionLosses)[number];
/** Why a turn the Conversation lost cannot be continued (#701). */
export const recoveryBlockers = [
  "insertion_unknown",
  "request_unavailable",
  "record_unavailable",
] as const;
export type RecoveryBlocker = (typeof recoveryBlockers)[number];
/**
 * What may be done about a Run's ended turn now, decided by the Host on the
 * whole Task: send its failed request again, continue it with a message, or
 * the reason a lost turn cannot be continued.
 */
export type RunRecovery =
  | { action: "retry" | "continue"; blocker: null }
  | { action: null; blocker: RecoveryBlocker };
/** What starting the execution process meets now (#701). */
export const executionAvailabilities = [
  "available",
  "held",
  "deferred",
  "paused",
] as const;
export const executionRefusals = [
  "shared_folder_moved",
  "shared_folder_unusable",
] as const;
export type ExecutionStatus = {
  availability: (typeof executionAvailabilities)[number];
  restartAvailable: boolean;
  /** Only while starts are paused because the process will not run as this
   * window starts it. */
  refusal?: (typeof executionRefusals)[number];
};
export type RunModelError = {
  agentRunId: string;
  category: (typeof modelErrorCategories)[number];
  message: string;
  code: string | null;
  type: string | null;
  requestId: string | null;
  httpStatus: number | null;
  retry: "retryable" | "not_retryable" | "unknown";
  retryAfterMs: string | null;
  attempts: string;
  truncated: boolean;
  hostRedacted: boolean;
  hostTruncated: boolean;
  source: "metask" | "custom_provider" | null;
};
export const runEnvironmentFaultKinds = [
  "connector",
  "working_directory",
  "command_start",
  "other",
] as const;
/** The fault that tripped AgentCore's environment-fault breaker, as it named
 * the tool and code. A connector is named by its MCP namespace. */
export type RunEnvironmentFault = {
  kind: (typeof runEnvironmentFaultKinds)[number];
  connectorNamespace: string | null;
  tool: string;
  code: string;
};
export type RunTerminal = {
  recordingIncomplete: boolean;
  outcome: RunOutcome;
  cause: RunCause | null;
  diagnosticDisposition: "absent" | "withheld";
  modelError: RunModelError | null;
  environmentFault: RunEnvironmentFault | null;
  feedback: RunFeedback;
  /** Recorded for this Run when its execution process was lost. */
  executionLoss: ExecutionLoss | null;
};
export type RunOutput = {
  commentary: string[];
  response: string;
  responseKind: "final" | "partial" | null;
  provisional: string;
  redacted: boolean;
  provisionalRedacted: boolean;
};
export type RunActivity =
  | {
      kind: "queued";
    }
  | {
      kind: "starting";
    }
  | {
      kind: "waiting_model";
    }
  | {
      kind: "thinking";
    }
  | {
      kind: "writing_response";
    }
  | {
      kind: "executing_tools";
      inFlight: string | null;
    }
  | {
      kind: "retrying_provider";
      attempt: string | null;
      max: string | null;
      delayMs: string | null;
    }
  | {
      kind: "waiting_user";
    }
  | {
      kind: "compacting_context";
    }
  | {
      kind: "finalizing";
    }
  | {
      kind: "stopping";
    };
export type ConversationCoverage = "included" | "excluded";
export const fileActionStates = [
  "ready",
  "revealed",
  "saved",
  "registered",
  "outputs_full",
  "opened",
  "open_unsupported",
  "open_failed",
  "path_copied",
  "copy_failed",
  "save_failed",
  "target_changed",
  "cleanup_failed",
  "busy",
  "missing",
  "restricted",
  "changed",
  "too_large",
  "cancelled",
  "timed_out",
  "stale_security",
  "unavailable",
  "failed",
] as const;
export type FileActionState = (typeof fileActionStates)[number];
export type FileAction =
  "open" | "reveal" | "copy_path" | "check_current" | "save" | "check";
export type FileActionHandler = (
  target: FileTarget,
  action: FileAction,
  signal: AbortSignal,
) => Promise<FileActionState>;
export const fileOpenKinds = ["browser", "default_app"] as const;
export type FileOpenKind = (typeof fileOpenKinds)[number];
export const outputKinds = ["image", "video", "audio", "file"] as const;
export type OutputKind = (typeof outputKinds)[number];
/// One output of a Run, whatever made it: what it is and where it shows in
/// the reply decide how it is shown. `kind`, `anchor` and `sizeBytes` are null
/// only for records from older history: a delivery with no kind or place, or
/// generated media with no bytes to check against. `contentVersion` is opaque:
/// a new one means the output holds other content than before, so what was
/// read of it is read again. It is null when there is no size, or the path is
/// hidden.
export type OutputView = {
  updated?: true;
  // Where the Host opens this file; absent when it does not.
  open?: FileOpenKind;
  id: string;
  displayPath: string;
  // What the reply calls the file, where a later turn renamed it.
  replyPath?: string;
  kind: OutputKind | null;
  anchor: PresentationAnchor | null;
  sizeBytes: string | null;
  contentVersion: string | null;
  redacted: boolean;
};
export type ConversationOutputView = OutputView & { runId: string };
export type InstructionUseState =
  | "applied"
  | "absent"
  | "empty"
  | "unreadable"
  | "rejected"
  | "update_failed"
  | "unavailable"
  | "not_installed";
export type InstructionUnreadableReason =
  | "access_denied"
  | "not_regular_file"
  | "outside_workspace"
  | "not_utf8"
  | "invalid_path"
  | "io_error";
/** What one instruction file contributed to a Run. */
export type InstructionUse = {
  state: InstructionUseState;
  truncated: boolean;
  /** Present exactly when `state` is `unreadable`. */
  reason: InstructionUnreadableReason | null;
};
/**
 * The user instructions a Run carried. Runtime-only: history from before the
 * current Host process, and Runs started without a Session to install into,
 * report null rather than a reconstructed answer.
 */
export type RunInstructions = {
  global: InstructionUse;
  /** Null where the working directory admits no project file. */
  project: (InstructionUse & { path: string | null }) | null;
};
export type RunView = {
  submission: InputSubmission | null;
  elapsedMs: string | null;
  submittedAtUnixMs: string | null;
  finishedAtUnixMs: string | null;
  instructions: RunInstructions | null;
  /** What memory the Run carried; null for history from before this Host. */
  memory: RunMemory | null;
  id: string;
  conversationCoverage: ConversationCoverage;
  /** Whether this run's own message can still be edited and rerun from. */
  editAdmitted: boolean;
  /** What may be done about this Run's ended turn now; null for nothing. */
  recovery: RunRecovery | null;
  /**
   * The model has lost this turn for good: the Conversation left it out, no
   * later turn took it up, and none can from the latest one.
   */
  forgotten: boolean;
  /**
   * Why the shared conversation does not have this turn, so that the model
   * does not remember it. Absent for every other turn.
   */
  leftConversation?: "rewound" | "not_saved";
  /** Only of a message AgentCore did not take in, because it or one before it
   * is over the model's context window by itself. */
  refusedInput?: {
    kind: "message_too_long" | "earlier_message_too_long";
    /** Its text is still to go back into the input. */
    returned: boolean;
    /** It was an edit in a shared conversation, which has lost the turn it was
     * to replace. */
    replacedTurnGone: boolean;
    /** The Run whose message to edit when an earlier one is in the way. */
    goBackTo: string | null;
  };
  /** Core compacted the Conversation by itself while this Run worked. */
  contextCompacted: boolean;
  phase: RunPhase;
  permissionProfile: PermissionProfile;
  permissionInteraction: PermissionInteraction;
  execution: {
    generation: string;
    protocol: Protocol;
    model: string;
  };
  input: RunInputView;
  additionalInputs: AdditionalInputView[];
  output: RunOutput;
  activity: RunActivity | null;
  terminal: RunTerminal | null;
  usage: {
    input: string;
    output: string;
    cacheRead: string;
    cacheCreation: string;
  };
  toolLog: RunToolLog;
  process: RunProcess;
  fileReferences?: RunFileReferences;
  fileChanges: RunFileChanges | null;
  outputs: OutputView[];
  /** Only of a turn whose calls ended without some of the files they had
   * made. */
  mediaJobs?: Record<"video" | "audio", LeftMediaCounts>;
};
/** How many files the gateway still makes for a turn whose calls ended first,
 * how many could not be asked about last, and how many will not come. */
export type LeftMediaCounts = {
  making: number;
  unanswered: number;
  lost: number;
  waitingForWorkspace: number;
  savedWaitingForWorkspace: number;
};
export type ConversationContext = {
  /** What the Conversation takes up of its model's window; null while no
   * reading holds for the Conversation and the model the Task has now. */
  usage: {
    usedTokens: string;
    windowTokens: string;
  } | null;
  pressure: {
    sourceRunId: string;
    currentTokens: string;
    warningThreshold: string;
    autoCompactThreshold: string;
    blockingLimit: string;
    severity: "warning" | "critical";
  } | null;
};
export const compactPhases = [
  "queued",
  "compacting",
  "stopping",
  "compacted",
  "no_change",
  "degraded",
  "aborted",
  "interrupted",
  "failed",
] as const;
export type CompactPhase = (typeof compactPhases)[number];
export const compactCauses = [
  "user_cancel",
  "account_logout",
  "session_close",
  "app_shutdown",
  "resource_limit",
  "agent_failure",
  "dependency_contract_failure",
] as const;
export type CompactCause = (typeof compactCauses)[number];
export type CompactView = {
  operationId: string;
  afterRunId: string;
  conversationCoverage: ConversationCoverage;
  phase: CompactPhase;
  cause: CompactCause | null;
  beforeContextTokens: string;
  afterContextTokens: string;
  usage: {
    input: string;
    output: string;
    cacheRead: string;
    cacheCreation: string;
  };
};
export type ActiveOperation =
  | {
      kind: "run";
      id: string;
    }
  | {
      kind: "compact";
      id: string;
    }
  | {
      kind: "restore";
      id: string;
    };
export type PendingUi = {
  requestId: string;
  runId: string;
  order: string;
  redacted: boolean;
  kind: "permission";
  toolNamespace: "builtin" | "host" | "mcp";
  tool: string;
  toolBinding: string;
  args: string;
  presentation:
    | { kind: "command"; command: string; description: string | null }
    | { kind: "read" | "write" | "edit" | "web_fetch"; target: string }
    | ScheduledTasksPermissionPresentation
    | SeparateTaskPermissionPresentation
    | null;
  previousPolicy?: true;
  availableChoices: PermissionChoice[];
  policyGeneration: string;
  canonicalArgumentsDigest: string;
  candidate:
    | {
        ruleId: string;
        scope: "exact_arguments";
      }
    | {
        ruleId: string;
        scope: "file_target";
        target: string;
      }
    | null;
  /** What a remembered answer covers when MetaWork offers its own scope. */
  remember: PermissionRemember | null;
  /**
   * Why a card that would offer to remember an allow offers only once: the
   * reviewer judged a deny, the card hides part of the request, or a command
   * runs code from a file or its own text. Null when the card offers
   * `allow_session`, or would not offer it anyway.
   */
  onceOnly: PermissionOnceOnly | null;
  /** Why MetaWork leaves the request to a person, when it knows. */
  reason: PermissionReason | null;
  /**
   * A scheduled run's request, which nobody may be watching: when it ends
   * unanswered (Unix milliseconds) if nobody answers, and the step is skipped.
   * Null for a run the user started.
   */
  unattendedDeadlineUnixMs: string | null;
};
/** A place whose reading MetaWork leaves to a person. */
export type SensitivePlace =
  | "ssh"
  | "gnupg"
  | "aws"
  | "azure"
  | "gcloud"
  | "kube"
  | "docker"
  | "gh"
  | "git_credentials"
  | "netrc"
  | "package_tokens"
  | "ai_tools"
  | "browser_profiles"
  | "os_credentials"
  | "metawork_data";
export type PermissionRemember =
  | {
      kind: "sensitive_read";
      place: SensitivePlace;
      /** read: one file's contents; list: names under a root (Glob); search: contents under a root (Grep). */
      access: "read" | "list" | "search";
      target: string | null;
    }
  | { kind: "domain"; host: string };
export type PermissionOnceOnly =
  "reviewer_denied" | "hidden_content" | "runs_code";
export type PermissionReason =
  | { kind: "sensitive_location" | "sensitive_command"; place: SensitivePlace }
  | { kind: "unverifiable_path" | "unverifiable_url" };
/**
 * A choice a permission card offers. No card offers a remembered denial
 * (`deny_session`): the Bridge still accepts one, but the Renderer never
 * sends it.
 */
export type PermissionChoice = "deny_once" | "allow_once" | "allow_session";
export type PermissionReviewCause =
  | "unavailable"
  | "reviewer_concern"
  | "rejection_limit"
  | "context_incomplete"
  | "timeout"
  | "call_failed"
  | "invalid_response"
  | "capacity"
  | "input_changed"
  | "state_changed"
  | "sensitive_location"
  | "unverifiable_target";
export type PermissionReview = {
  /** `superseded`: answered, or the run ended, while the reviewer still held the request. Not a failure. */
  outcome:
    | "allow_once"
    | "deny"
    | "needs_user"
    | "failed"
    | "not_started"
    | "superseded";
  cause: PermissionReviewCause | null;
  reason: string | null;
  /** How long the request was under review. Null when it never reached the reviewer, or it was recorded before this was kept. */
  durationMs: string | null;
  /** Tokens the reviewer's model reported. Null unless it replied. */
  usage: {
    input: string;
    output: string;
    cacheRead: string;
    cacheCreation: string;
  } | null;
};
export type UiRecord = {
  afterOutputCount?: number;
  review: PermissionReview | null;
  answeredBy: "user" | "reviewer" | "policy" | null;
  /**
   * Why MetaWork's own rules answered: a remembered choice (`grant`), a hard
   * limit, or a host the user wrote in the Task. Present exactly when
   * `answeredBy` is `policy`.
   */
  policyBasis: "grant" | "hard_limit" | "user_named_host" | null;
  reviewAuthority?: { approvalRevision: string; policyGeneration: string };
  reviewReason: string | null;
  requestId: string;
  runId: string;
  order: string;
  kind: "permission";
  state:
    | "allowed_once"
    | "allowed_always"
    | "denied"
    | "denied_session"
    | "cancelled"
    /** Nobody answered a scheduled run's request in time: the step was skipped. */
    | "unanswered"
    /** The user inserted a message the model had not seen: the step was dropped. */
    | "skipped_for_input";
  agentRequestId: string;
  permission: PermissionHistory | null;
  detail: string;
  itemCount: number;
  detailTruncated: boolean;
  redacted: boolean;
};
export type PermissionHistory = {
  requestId: string;
  matchedRuleId: string;
  toolNamespace: "builtin" | "host" | "mcp";
  toolName: string;
  toolBinding: string;
  canonicalArgumentsDigest: string;
  decision: "allow" | "ask" | "deny";
  source:
    | "core_safety"
    | "active_skill"
    | "explicit_deny"
    | "session_deny"
    | "explicit_ask"
    | "explicit_allow"
    | "session_allow"
    | "builtin_classification"
    | "mode_fallback"
    | "callback";
  policyGeneration: string;
  usedSessionRule: boolean;
  callbackOutcome:
    "answered" | "user_cancelled" | "unavailable" | "contract_failure" | null;
};
export type TaskMcpAuthority =
  | {
      kind: "ready";
      selection: "selected" | "none";
    }
  | {
      kind: "unavailable";
      selection: null;
    };
export type TaskModelSelectionAvailability =
  "available" | "catalog_loading" | "catalog_unavailable" | "task_unavailable";
export type ApprovalFailureReason = (typeof approvalFailureReasons)[number];
export type TaskApprovalChange = {
  revision: string;
  targetMode: ApprovalMode;
  state: "pending" | "recovering" | "outcome_unknown";
};
export type TaskApprovalResult = TaskApprovalResultWire &
  (
    | {
        outcome: "verifying" | "completed";
        reason: null;
      }
    | {
        outcome: "failed";
        reason: ApprovalFailureReason;
      }
  );
export const sendInputReasons = [
  "session_releasing",
  "session_capacity",
  "session_close_failed",
  "binding_changed",
  "binding_unavailable",
  "models_catalog_loading",
  "models_catalog_failed",
  "metask_authorization_required",
  "metask_authorization_recovering",
  "metask_connection_unavailable",
  "session_poisoned",
  "checkpoint_unavailable",
  "execution_rebind_required",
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
  "unsupported_input",
  "unsupported_attachment",
  "capacity_reached",
  "shutting_down",
  "run_changed",
  "run_not_ready",
  "run_stopping",
  "too_late",
  "invalid_input",
  "resource_limit",
  "checkpoint_budget_required",
  "admission_failed",
  "continuation_cancelled",
  "approval_mode_change",
  "edit_and_rerun",
  "rewind_compacted",
  "rewind_position_rejected",
  "rewind_failed",
  "combined_input_too_large",
  "checkpoint_failed",
  "schedule_failed",
  "previous_run_ended",
  "continue_unavailable",
  "conversation_moved_on",
  "edit_continued_elsewhere",
  "shared_conversation_unavailable",
  "model_not_changed",
  "edit_model_not_changed",
] as const;
export type SendInputReason = (typeof sendInputReasons)[number];
/** What the user chose for a message sent while a Run is running. */
export type InputDelivery = "next_run" | "current_run";
/** Why a queued message cannot be inserted into the Run in flight now. */
export const insertBlockers = [
  "not_waiting",
  "rewind",
  "unsupported_input",
  "no_run",
  "skill_run",
  "run_finishing",
  "run_stopping",
  "capacity_reached",
] as const;
export type InsertBlocker = (typeof insertBlockers)[number];
/** Why an insert the user asked for did not fit the Run it named. */
export const insertNotices = [
  "combined_input_too_large",
  "checkpoint_budget_required",
  "resource_limit",
] as const;
export type InsertNotice = (typeof insertNotices)[number];
/** Where a waiting message stands in its Task's queue. */
export type WaitingInputQueue = {
  phase: "queued" | "inserting" | "starting";
  insertBlocker: InsertBlocker | null;
  insertNotice: InsertNotice | null;
};
export type InsertInputResult = { taskId: string; operationId: string } & (
  | { accepted: true; reason: null }
  | { accepted: false; reason: InsertBlocker | "task_unavailable" }
);
/** Of a queued message asked for in place of the Run in flight. */
export type InterruptInputResult = { taskId: string; operationId: string } & (
  | { accepted: true; reason: null }
  | {
      accepted: false;
      reason:
        | InsertBlocker
        | "run_changed"
        | "history_unconfirmed"
        | "task_unavailable";
    }
);
export const withdrawInputReasons = [
  "not_waiting",
  "starting",
  "task_unavailable",
] as const;
export type WithdrawInputResult = { taskId: string; operationId: string } & (
  | { withdrawn: true; reason: null }
  | { withdrawn: false; reason: (typeof withdrawInputReasons)[number] }
);
/** Why a waiting message was not stopped (#701): never that it is starting. */
export const stopInputReasons = withdrawInputReasons;
export type StopInputResult = { taskId: string; operationId: string } & (
  | { stopped: true; reason: null }
  | { stopped: false; reason: (typeof stopInputReasons)[number] }
);
export type TurnStartAnswerResult = { taskId: string; operationId: string } & (
  { answered: true; reason: null } | { answered: false; reason: "stale" }
);
export type TurnStartView = {
  state: "reading" | "question" | "returned" | "notice";
  operationId: string | null;
  revision: string;
  projectUnreadable: boolean;
  referencesUnresolved: boolean;
  previousUnreturned: boolean;
  projectReason:
    | "access_denied"
    | "not_regular_file"
    | "outside_workspace"
    | "not_utf8"
    | "invalid_path"
    | "io_error"
    | null;
  globalReason:
    | "access_denied"
    | "not_regular_file"
    | "outside_workspace"
    | "not_utf8"
    | "invalid_path"
    | "io_error"
    | null;
  skillSkipped: boolean;
};
export const deleteInputReasons = ["not_stopped", "task_unavailable"] as const;
export type DeleteInputResult = { taskId: string; operationId: string } & (
  | { deleted: true; reason: null }
  | { deleted: false; reason: (typeof deleteInputReasons)[number] }
);
export const executionRestartOutcomes = [
  "resumed",
  "not_held",
  "shutting_down",
] as const;
export type ExecutionRestartOutcome = (typeof executionRestartOutcomes)[number];
export type InputSizeLimit = { measured: string; limit: string };
export type SendInputResult = {
  operationId: string;
  taskId: string;
} & (
  | {
      outcome: "accepted";
      reason: null;
    }
  | {
      outcome: "rejected";
      reason: SendInputReason;
      inputSize?: InputSizeLimit;
    }
);
export type InputSubmission = {
  presentationOrder: string | null;
  operationId: string;
  receivedAtUnixMs: string | null;
  anchorRunId: string | null;
  afterOutputCount: number;
};
export type WaitingInputView = {
  inputSize?: InputSizeLimit;
  submission: InputSubmission;
  input: SentInputView;
  state: "waiting" | "failed" | "cancelled" | "interrupted";
  reason: SendInputReason | null;
  /** Non-null while the message is in the queue, which an edit never is. */
  queue: WaitingInputQueue | null;
  blockingTaskId?: string;
  retryAvailable?: true;
};
export type AdditionalInputView = {
  submission: InputSubmission | null;
  id: string;
  afterOutputCount: number;
  operationId: string;
  text: string;
  quotes?: readonly MessageQuote[];
  redacted: boolean;
  sequence: number | null;
  adoptedTurn: number | null;
  order: string | null;
  state:
    | "pending"
    | "adopted"
    | "unadopted"
    | "unknown"
    | "continuing"
    | "transferred";
  transferredToRunId: string | null;
  continuationReason: SendInputReason | null;
  retryAvailable?: true;
};
export const taskNavigationSignals = [
  "attention",
  "running",
  "failed",
  "interrupted",
] as const;
export const taskActionBlockers = [
  "busy",
  "closing",
  "deleting",
  "history_read_only",
  "no_history",
  "unavailable",
] as const;
export type TaskActionBlocker = (typeof taskActionBlockers)[number];

export const goalStates = [
  /** A turn goes on, or whether it reached the goal is being asked. */
  "active",
  /** A video or an audio file is still being made. */
  "files",
  /** The user is asked for what `reason` says. */
  "ask",
  /** The user declined a step. */
  "declined",
  "unfinished",
  "limit",
  /** Nobody could tell whether it is reached. */
  "unconfirmed",
  /** It cannot be reached, or was called off, for `reason`. */
  "blocked",
  "paused",
  /** Paused because MetaWork ended meanwhile. */
  "restarted",
  "done",
] as const;

/** What the Task works toward by itself. */
export type TaskGoalView = {
  objective: string;
  state: (typeof goalStates)[number];
  /** It goes no further once this turn is over. */
  pausing: boolean;
  reason: string | null;
  /** What its turns took so far, the one under way included. */
  elapsedMs: string;
  /** Whether it goes on by itself once the user says so. */
  resumable: boolean;
};

export const modelInputBlockers = [
  "binding_unavailable",
  "models_catalog_loading",
  "models_catalog_failed",
  "metask_authorization_required",
  "metask_authorization_recovering",
  "metask_connection_unavailable",
] as const;

export const sharedStates = [
  "closed",
  "free",
  "held_idle",
  "held_busy",
  "held_unsupported",
  "handing_over",
  "requesting",
  "deleted",
  "too_large",
  "unavailable",
  "syncing",
  "idle",
  "busy",
  "yielding",
] as const;
export const sharedProducts = ["metacodes", "metawork", "other"] as const;
export const sharedBusyReasons = [
  "run",
  "compact",
  "awaiting_user",
  "background_job",
  "migrating",
] as const;
export const newTasksNotSharedReasons = [
  "turned_off",
  "metacodes_elsewhere",
  "metacodes_fell_back",
  "network_path",
  "confirming",
  "unconfirmed",
  "directory_missing",
  "cannot_open",
  "not_absolute",
  "overlaps_metawork",
  "path_unusable",
  "no_home",
] as const;
export const sharedFolderStates = ["confirming", "not_this_run"] as const;
export const sharedRootProblems = ["unavailable", "moved", "emptied"] as const;
export const sharedTakeovers = [
  "none",
  "confirming",
  "asking",
  "requesting",
  "refused",
] as const;
export const sharedRefusals = [
  "run",
  "compact",
  "awaiting_user",
  "background_job",
  "migrating",
  "host_queue",
  "host_busy",
  "share_copy_unsaved",
  "no_response",
  "unsupported",
  "request_pending",
  "syncing",
  "failed",
] as const;
export const sharedNotices = [
  "none",
  "now_free",
  "not_taken_over",
  "already_free",
  "lost_race",
  "message_returned",
  "load_failed",
  "copy_unwritable",
  "checkpoint_unusable",
] as const;
export const sharedTaskActions = [
  "take_over",
  "confirm",
  "cancel",
  "retry",
  "open_from_copy",
  "dismiss",
] as const;
export type SharedTaskAction = (typeof sharedTaskActions)[number];
/** A Task's row about the conversation it shares. */
export type TaskSharingRow = {
  /** Null until it was looked at. */
  state: (typeof sharedStates)[number] | null;
  product: (typeof sharedProducts)[number];
};
/** One part of a message somebody wrote elsewhere, as far as it is shown. */
export type SharedMessagePart =
  | { kind: "text"; text: string }
  | { kind: "tool_use"; id: string; name: string; input: string }
  | { kind: "tool_result"; id: string; content: string; failed: boolean }
  | { kind: "image" }
  | { kind: "unknown" };
export type SharedMessage = {
  index: number;
  role: "user" | "assistant" | "other";
  /** Something of it was left out for its length. */
  truncated: boolean;
  parts: SharedMessagePart[];
};
export type SharedMessagesPage = {
  generation: string;
  requestId: string;
  /** Stale: the view names another version by now. */
  state: "ready" | "stale";
  /** The first message the Host holds: what is before it was let go. */
  first: number;
  messages: SharedMessage[];
  next: number | null;
};
export const sharedSegmentKinds = [
  "interrupted_run",
  "metacodes",
  "other",
] as const;
/** Messages of the shared conversation, both ends included, that the Task's
 * history has taken in without having written them. */
export type SharedSegment = {
  first: number;
  last: number;
  kind: (typeof sharedSegmentKinds)[number];
  /** The Run they follow; null before the first one. */
  afterRunId: string | null;
};
export const sharedSegmentStates = [
  "loading",
  "ready",
  "failed",
  "gone",
] as const;
export type SharedSegments = {
  /** Gone: the Task shares nothing any more. */
  state: (typeof sharedSegmentStates)[number];
  /** What can be read now, page by page. */
  version: number | null;
  /** Earlier ones that are not listed. */
  omitted: number;
  items: SharedSegment[];
};
/** What the open Task tells of the conversation it shares. */
export type TaskSharing = {
  state: (typeof sharedStates)[number];
  product: (typeof sharedProducts)[number];
  pid: number | null;
  reason: (typeof sharedBusyReasons)[number] | null;
  sinceMs: number | null;
  wakeups: number;
  previousExecution: boolean;
  checking: boolean;
  loading: boolean;
  loadFailed: boolean;
  newerFormat: boolean;
  root: (typeof sharedRootProblems)[number] | null;
  takeover: (typeof sharedTakeovers)[number];
  refusal: (typeof sharedRefusals)[number] | null;
  notice: (typeof sharedNotices)[number];
  /** It went on from the shared copy: grants of the session are gone. */
  fromCopy: boolean;
  /** Timed loops that ended when MetaWork let go of it. */
  wakeupsEnded: number;
  /** A message was not sent: somebody had just written there. */
  messageReturned: boolean;
  /** An edit was not sent: it can no longer replace its message. */
  editReturned: boolean;
  loaded: number;
  controls: {
    send: boolean;
    /** Null: the button is not shown. */
    takeOver: boolean | null;
    rename: boolean;
    archive: boolean;
    delete: boolean;
    change: boolean;
    copy: boolean;
  };
  content: {
    version: number;
    total: number;
    begins: number;
    rewritten: boolean;
    compactBoundary: number;
    writer: (typeof sharedProducts)[number];
    /** The Run it follows; null before the first one. */
    afterRunId: string | null;
  } | null;
  /** The shared folder, when it is the trouble. */
  folder: string | null;
  /**
   * With `too_large` alone: nobody can open the conversation any more, and
   * whether the Task can go on in MetaWork from what was saved there.
   */
  canKeep?: boolean;
};
export type TaskView = {
  /** Only a Task that shares a conversation has it. */
  sharing?: TaskSharing;
  /**
   * The Task is not shared any more, and nobody asked for that: its shared
   * conversation could not be made. There until it is dismissed.
   */
  sharingEnded?: true;
  /** Nor is this one, whose conversation got too large. Until dismissed. */
  sharingOutgrown?: true;
  /** It was shared once, and what is said now is saved in MetaWork alone. */
  savedHereOnly?: true;
  /** Only a Task others wrote in has it, also once it shares nothing. */
  sharedSegments?: SharedSegments;
  conversationOutputs?: ConversationOutputView[];
  modelInputBlocker?: (typeof modelInputBlockers)[number];
  sessionCloseRetryAvailable?: true;
  signal: (typeof taskNavigationSignals)[number] | null;
  compactBlocker: TaskActionBlocker | null;
  checkpointLimitAtRun?: string | null;
  inputReady: boolean;
  inputAcceptance: {
    available: boolean;
    reason: SendInputReason | null;
  };
  inputSubmissions: WaitingInputView[];
  goal?: TaskGoalView;
  approvalMode: ApprovalMode;
  approvalRevision: string;
  availableApprovalModes: ApprovalMode[];
  approvalChange: TaskApprovalChange | null;
  approvalResult: TaskApprovalResult | null;
  permissionReviewState: "idle" | "reviewing" | "needs_user";
  permissionReviewExplanation: {
    cause: PermissionReviewCause;
    reason: string | null;
  } | null;
  /** When the review now under way began (Unix milliseconds). Null unless `permissionReviewState` is `reviewing`. */
  permissionReviewStartedAtUnixMs: string | null;
  id: string;
  recentOrder: string;
  title: string;
  projectId: string | null;
  workspaceId: string;
  permissionProfile: PermissionProfile;
  binding: {
    epoch: string;
    availability: "available" | "unavailable";
    protocol: Protocol;
    model: string;
    executionGeneration: string;
    unavailableReason: "runtime_detached" | null;
  };
  modelIntent: {
    modelRef: ModelRef;
    selectionRevision: string;
    state: "committed" | "outcome_unknown";
  } | null;
  /** The effort of the Task's next Run; null when its model offers none. */
  reasoningEffort: ReasoningEffort | null;
  modelSelectionAvailability: TaskModelSelectionAvailability;
  /** Null until this process creates the Session or a Run replaces its MCP selection. */
  mcpAuthority: TaskMcpAuthority | null;
  skillCatalog: SkillCatalogView;
  lifecycle: "open" | "closing";
  deletionStatus: "idle" | "deleting" | "failed";
  continuationAvailable: boolean;
  continuationUnavailableReason:
    | "session_poisoned"
    | "closing"
    | "task_archived"
    | "session_recovery_required"
    | "session_recovery_in_progress"
    | "session_recovery_failed"
    | "persistence_unavailable"
    | "checkpoint_unavailable"
    | "execution_rebind_required"
    | "workspace_unavailable"
    | "authority_unavailable"
    | "runtime_unavailable"
    | "history_read_only"
    /** Nothing has the conversation any more: it never goes on. */
    | "conversation_lost"
    | null;
  continuationRecoveryAvailable: boolean;
  archived: boolean;
  unreadCompletionRunId: string | null;
  restorePermission: {
    restoredRules: string;
    invalidatedRules: string;
  } | null;
  activeOperation: ActiveOperation | null;
  currentRunId: string;
  currentRunPhase: NonTerminalRunPhase | null;
  context: ConversationContext;
  runs: RunView[];
  compacts: CompactView[];
  pendingUi: PendingUi | null;
  uiHistory: UiRecord[];
};
export type SearchCursor = {
  revision: string;
  securityEpoch: string;
  task: string;
  run: string;
  part: string;
  offset: string;
};
export type SearchHit = {
  taskId: string;
  runId: string | null;
  part: string;
  kind: "task" | "instruction" | "completion";
  detail: string;
};
export type SearchPage = {
  stale: boolean;
  results: SearchHit[];
  nextCursor: SearchCursor | null;
};
export type ViewScope = {
  taskId: string | null;
  beforeRunId: string | null;
  runLimit: number;
  management: "none" | "skills" | "mcp" | "schedules";
  search: boolean;
  searchQuery: string;
  searchCursor: SearchCursor | null;
  receipts: {
    taskId: string;
    operationId: string;
  }[];
};
export const initialViewScope: ViewScope = {
  taskId: null,
  beforeRunId: null,
  runLimit: 4,
  management: "none",
  search: false,
  searchQuery: "",
  searchCursor: null,
  receipts: [],
};
export function sameViewPageScope(a: ViewScope, b: ViewScope): boolean {
  return (
    a.taskId === b.taskId &&
    a.beforeRunId === b.beforeRunId &&
    a.runLimit === b.runLimit &&
    a.management === b.management &&
    a.search === b.search &&
    a.searchQuery === b.searchQuery &&
    JSON.stringify(a.searchCursor) === JSON.stringify(b.searchCursor)
  );
}
export function sameViewScope(a: ViewScope, b: ViewScope): boolean {
  return (
    sameViewPageScope(a, b) &&
    a.receipts.length === b.receipts.length &&
    a.receipts.every(
      (query, index) =>
        query.taskId === b.receipts[index]!.taskId &&
        query.operationId === b.receipts[index]!.operationId,
    )
  );
}
export function cloneViewScope(scope: ViewScope): ViewScope {
  return {
    ...scope,
    searchCursor: scope.searchCursor ? { ...scope.searchCursor } : null,
    receipts: scope.receipts.map((query) => ({ ...query })),
  };
}
/** Upper bound of a Run manifest excerpt in UTF-8 bytes, shared with Product. */
export const runExcerptMaxBytes = 180;
export type RunManifest = Pick<
  RunView,
  | "id"
  | "phase"
  | "permissionProfile"
  | "permissionInteraction"
  | "submittedAtUnixMs"
  | "terminal"
> & {
  contentVersion: string;
  /**
   * Start of the Run's own input in its readable form (text, `/skill args`,
   * or text then attachment names), whitespace folded. Null when Product
   * withholds it: a redacted input or one holding a known credential. Empty
   * for a retry, which has no message.
   */
  excerpt: string | null;
};
export const sharedChanges = ["rename", "archive", "delete"] as const;
/** Why a change of a shared Task did not happen (`sharing.manage.Why`). */
export const sharedChangeRefusals = [
  "in_use",
  "handing_over",
  "content_changed",
  "copies_differ",
  "newer_format",
  "busy",
  "root_unavailable",
  "root_moved",
  "root_emptied",
  "deleted",
  "workspace_missing",
  "no_answer",
  "failed",
] as const;
export type SharedChangeRefusal = (typeof sharedChangeRefusals)[number];
/** The copy a Task shares with other products. */
export type SharedCopyView = {
  /** Another product can see the conversation. */
  published: boolean;
  archiving: boolean;
  /** A deletion waits until something can be said about the copy. */
  deletionHeld: boolean;
  refused: {
    change: (typeof sharedChanges)[number];
    why: SharedChangeRefusal;
  } | null;
};
export type TaskSummary = Pick<
  TaskView,
  | "id"
  | "signal"
  | "recentOrder"
  | "title"
  | "workspaceId"
  | "projectId"
  | "archived"
  | "lifecycle"
  | "deletionStatus"
  | "permissionReviewState"
  | "currentRunPhase"
  | "activeOperation"
  | "unreadCompletionRunId"
> & {
  sharing?: TaskSharingRow;
  /** The Task and the turn in it that started this one; left out of others. */
  startedBy?: { taskId: string; runId: string };
  lastReplyAtUnixMs?: string;
  /** Left out of a Task that shares nothing. */
  sharedCopy?: SharedCopyView;
  archiveBlocker: TaskActionBlocker | null;
  deleteBlocker: TaskActionBlocker | null;
  pinned: boolean;
  historyReadOnly: boolean;
  activeCompactPhase: CompactView["phase"] | null;
  lastCompactPhase: CompactView["phase"] | null;
  latestTerminal: Pick<
    NonNullable<RunView["terminal"]>,
    "outcome" | "cause"
  > | null;
};
export const viewBlockNames = [
  "context",
  "workspaces",
  "taskIndex",
  "taskPage",
  "historyPage",
  "management",
  "searchIndex",
] as const;
export type ViewBlockName = (typeof viewBlockNames)[number];
export type ViewVersions = Record<ViewBlockName, string>;
export const emptyViewVersions: ViewVersions = {
  context: "0",
  workspaces: "0",
  taskIndex: "0",
  taskPage: "0",
  historyPage: "0",
  management: "0",
  searchIndex: "0",
};
export type AppSnapshot = {
  inbox: InboxView;
  revision: string;
  execution: ExecutionStatus;
  blockVersions: ViewVersions;
  securityEpoch: string;
  historyEpoch: string;
  scope: ViewScope;
  taskIndex: TaskSummary[];
  receipts: {
    taskId: string;
    operationId: string;
    observed: boolean;
  }[];
  searchIndex: SearchPage | null;
  taskPage: {
    beforeRunId: string | null;
    nextBeforeRunId: string | null;
    runManifest: RunManifest[];
    task: TaskView;
    turnStart: TurnStartView | null;
    officeRequest: OfficeRequestView | null;
  } | null;
  historyPage: {
    beforeRunId: string;
    nextBeforeRunId: string | null;
    runs: RunView[];
  } | null;
  /** Only while new Tasks are shared: the folder they are shared in, null when
   * the Host cannot show it. Never beside `newTasksNotShared`. */
  newTasksShared?: { path: string | null };
  /** Only while new Tasks are not shared and the Host can show why. */
  newTasksNotShared?: {
    reason: (typeof newTasksNotSharedReasons)[number];
    /** The folder MetaCodes uses, or else the shared one. */
    path: string | null;
  };
  /** Only while the shared folder is not in use: whether it may still be. */
  sharedFolder?: (typeof sharedFolderStates)[number];
  automaticWorkspaceRoot: {
    generation: string;
    mode: "system_default" | "custom" | null;
    canonicalRoot: string | null;
    health:
      | "ready"
      | "path_unavailable"
      | "persistence_unavailable"
      | "read_failed"
      | "corrupt"
      | "write_failed"
      | "outcome_unknown";
    redacted: boolean;
    canChoose: boolean;
    canReset: boolean;
    canRetry: boolean;
  };
  capabilities: {
    taskHistoryPersistence: boolean;
    taskHistoryPersistenceHealth:
      | "unavailable"
      | "ready"
      | "degraded"
      | "read_failed"
      | "corrupt"
      | "write_failed"
      | "outcome_unknown";
    taskHistoryRecoveryAvailable: boolean;
    /** Saved Tasks this version cannot open; kept unchanged on disk. */
    retainedTaskHistoryCount: string;
    conversationRecovery: boolean;
    executionRebind: boolean;
    structuredPlan: boolean;
    typedOutputs: boolean;
    typedFileChanges: boolean;
    persistentWorkspacePermissions: boolean;
    permissionProfiles: boolean;
    automaticWorkspaces: boolean;
    scheduledTasks: boolean;
    scheduledTaskPersistence: boolean;
    scheduledTaskPersistenceHealth:
      | "unavailable"
      | "ready"
      | "read_failed"
      | "corrupt"
      | "write_failed"
      | "outcome_unknown";
    scheduledTaskRecoveryAvailable: boolean;
    backgroundScheduleWake: boolean;
    localSkillManagement: boolean;
    composerSkillVersion: string;
    managementSkillVersion: string;
    skillManagementHealth:
      | "unavailable"
      | "ready"
      | "read_failed"
      | "corrupt"
      | "write_failed"
      | "outcome_unknown";
    customProviderManagement: boolean;
    customProviderSecretCapture: boolean;
    customModelTest: boolean;
    mcpManagement: boolean;
    mcpConnectionApproval: boolean;
    mcpSecretCapture: boolean;
    mcpSecretMaxBytes: number;
    mcpOAuth: boolean;
    attachments: {
      enabled: boolean;
      imageFormats: Array<"png" | "jpeg" | "webp">;
      maxFiles: string;
      maxFileBytes: string;
      maxStagedBytes: string;
    };
  };
  permissions: {
    availableModes: ApprovalMode[];
    defaultMode: ApprovalMode;
    availableProfiles: PermissionProfile[];
    defaultProfile: PermissionProfile;
  };
  account: AccountView;
  models: ModelsView;
  newTaskAdmission: NewTaskAdmissionView;
  /** Tasks whose Metask Run or compaction signing out would stop now. */
  metaskStopTargets: number;
  skillManagement: SkillManagementSummary | null;
  mcp: McpManagementView | null;
  mcpConnectors: McpConnector[];
  mcpInstallation: McpInstallation;
  officeComponent: OfficeComponentView;
  workspaces: WorkspaceView[];
  scheduledTasks: ScheduledTaskView[] | null;
  tasks: TaskView[];
};
export type GlobalInstructionsState =
  | "ready"
  | "absent"
  | "too_large"
  | "unreadable"
  | "contains_credential"
  | "unavailable";
/** The global instructions file as the Settings editor loads it. */
export type GlobalInstructionsView = {
  /** Null exactly when there is no trusted home (`unavailable`). */
  path: string | null;
  state: GlobalInstructionsState;
  /** The file's text, present exactly when `ready`. */
  text: string | null;
  /** What a save must name: the loaded bytes' digest, or `absent`. Null
   * where the editor may not replace the file. */
  revision: string | null;
  byteLength: string | null;
  reason: InstructionUnreadableReason | null;
  /** The most UTF-8 bytes a save may carry. */
  limitBytes: number;
};
export type GlobalInstructionsSaveOutcome =
  | "saved"
  | "conflict"
  | "too_large"
  | "invalid_text"
  | "contains_credential"
  | "write_failed"
  | "unavailable";
export type GlobalInstructionsSaveResult = {
  outcome: GlobalInstructionsSaveOutcome;
  /** The file's revision now: the saved text, or the outside change. */
  revision: string | null;
};
export type AutomaticWorkspaceRootMutationResult = {
  outcome: "applied" | "cancelled";
};
export const workspaceOpenFailureReasons = [
  "workspace_unavailable",
  "directory_unavailable",
  "system_open_failed",
] as const;
export type WorkspaceOpenFailureReason =
  (typeof workspaceOpenFailureReasons)[number];
export type WorkspaceOpenResult =
  { opened: true } | { opened: false; reason: WorkspaceOpenFailureReason };
export type PersistenceRecoveryOutcome =
  | "recovered"
  | "stale_revision"
  | "not_required"
  | "unavailable"
  | "failed"
  | "outcome_unknown"
  | "shutting_down"
  /** Nothing was replaced: the store can be read now, after a restart. */
  | "readable";
export type WorkspaceView = {
  id: string;
  epoch: string;
  kind: "manual" | "automatic";
  projectEntry: boolean;
  projectPinned: boolean;
  displayName: string;
  canonicalRoot: string;
  redacted: boolean;
  authorization:
    "available" | "removing" | "reauthorization_required" | "checking";
  lastRemovalFailure: "task_close_failed" | null;
  recentOrder: string;
  signals: {
    running: number;
    attention: number;
    failedOrInterrupted: number;
  };
};
export type SkillCatalogAvailability =
  "uninitialized" | "loading" | "ready" | "degraded" | "unavailable";
export type SkillCatalogView = {
  availability: SkillCatalogAvailability;
  redacted: boolean;
  revision: string | null;
  selectionRevision: string | null;
  skills: {
    skillId: string;
    skillPolicyKey: string;
    invocationName: string;
    displayName: string;
    description: string;
    argumentNames: string[];
    maxValues: number;
    enabled: boolean;
  }[];
  issues: {
    code:
      | "invalid_definition"
      | "source_conflict"
      | "invalid_resource"
      | "invalid_invocation_name";
    invocationName: string | null;
  }[];
};
export const skillSourceCheckStates = [
  "checking",
  "missing",
  "checked",
  "error",
] as const;
export const skillSourceCheckReasons = [
  "unreadable",
  "unsupported_entry",
  "changed",
] as const;
export const skillOriginEcosystems = ["agents"] as const;
export const skillOriginScopes = ["personal", "project"] as const;
export type SkillSourceRootId =
  "agents.user.default" | "agents.workspace.default";
export type SkillSourceDiscovery =
  | {
      sourceId: SkillSourceRootId;
      state: (typeof skillSourceCheckStates)[number];
      reason: (typeof skillSourceCheckReasons)[number] | null;
    }[]
  | null;
export type SkillReadScope = Extract<
  SkillImportTarget,
  { kind: "project" | "personal" }
>;
export type SkillReader = "composer" | "management";
// The Host alone decides whether a scope is readable now. An unavailable
// scope is an answer, not a failure; the reader version changes when it is.
export type SkillScopeView =
  | {
      available: true;
      catalog: SkillCatalogView;
      sourceDiscovery: SkillSourceDiscovery;
      management: SkillManagementView | null;
    }
  | {
      available: false;
      catalog: null;
      sourceDiscovery: null;
      management: null;
    };
export type SkillManagementSummary = Pick<
  SkillManagementView,
  "availability" | "enablementAvailability" | "importOperation"
>;
export type SkillManagementView = {
  importOperation: SkillImportOperation | null;
  availability: AppSnapshot["capabilities"]["skillManagementHealth"];
  enablementAvailability: AppSnapshot["capabilities"]["skillManagementHealth"];
  assets: {
    installId: string | null;
    sourceKind: "local_package" | "local_directory" | "builtin" | "external";
    origin: {
      ecosystem: (typeof skillOriginEcosystems)[number];
      scope: (typeof skillOriginScopes)[number];
    } | null;
    scope:
      | {
          kind: "personal";
          workspaceId: null;
        }
      | {
          kind: "project";
          workspaceId: string;
        }
      | {
          kind: "external";
          workspaceId: null;
        };
    managementState:
      | "ready"
      | "pending_verification"
      | "recovery_required"
      | "externally_managed";
    skillId: string | null;
    skillPolicyKey: string | null;
    invocationName: string;
    displayName: string;
    description: string;
    argumentNames: string[];
    maxValues: number;
    canExport: boolean;
    canReimport: boolean;
    canUninstall: boolean;
    canRetry: boolean;
    enabled: boolean | null;
    enablementState: "inherit" | "enabled" | "disabled" | null;
    canSetEnabled: boolean;
    selectionRevision: string | null;
    issueCodes: SkillCatalogView["issues"][number]["code"][];
  }[];
};
export const mcpAvailabilities = ["unavailable", "ready", "degraded"] as const;
export const mcpManagementHealthValues = [
  "unavailable",
  "ready",
  "recovery_required",
  "outcome_unknown",
] as const;
export const mcpRuntimeAlignmentValues = [
  "current",
  "restart_required",
  "unknown",
] as const;
export const mcpApplyStatusValues = [
  "current",
  "pending",
  "waiting_auth",
  "applying",
  "rejected",
  "failed",
  "capacity",
  "unknown",
] as const;
export const mcpConfigurationApplyValues = [
  "idle",
  "applying",
  "failed",
] as const;
export const mcpRuntimeStatusValues = [
  "not_loaded",
  "ready",
  "disabled",
  "needs_authentication",
  "unreachable",
  "invalid_catalog",
  "disconnected",
] as const;
export const mcpConnectionRecoveryValues = ["reconnecting", "stopped"] as const;
/**
 * Why an MCP server's row needs the person, in Product's terms; the
 * Renderer words each code (`mcp.diagnostic.<code>`). Product writes no
 * sentence. `__fixtures__/mcp-diagnostics.fixture` lists every code Product
 * writes; both ends test against it.
 */
export const mcpDiagnosticValues = [
  "runtime_outcome_unknown",
  "authorization_recovery_pending",
  "connection_capacity_full",
  "process_handshake_incomplete",
  "executable_missing",
  "executable_access_denied",
  "executable_invalid",
  "process_spawn_failed",
  "host_resources_unavailable",
  "process_stdio_closed",
  "process_close_timed_out",
  "refresh_not_scheduled",
  "refresh_paused",
  "catalog_expired",
  "configuration_not_applied",
  "catalog_unavailable",
  "catalog_not_observed",
  "credential_unavailable",
  "server_unavailable",
  "configuration_or_catalog_invalid",
  "server_access_denied",
] as const;
export const mcpNewTaskAccessValues = [
  "available",
  "not_allowed",
  "restart_required",
  "unavailable",
] as const;
export const mcpAuthorizationStatusValues = [
  "not_required",
  "missing_static_secret",
  "missing_oauth_client_secret",
  "client_registration_required",
  "consent_required",
  "authorizing",
  "refreshing",
  "ready",
  "reauth_required",
  "capability_unavailable",
] as const;
export const mcpAuthorizationPhaseValues = [
  "discovering",
  "awaiting_consent",
  "registering",
  "awaiting_browser",
  "exchanging",
  "refreshing",
  "cancelling",
] as const;
export const mcpAuthorizationFailureSteps = [
  "discovery",
  "registration",
  "authorization",
  "token_exchange",
] as const;
export const mcpAuthorizationFailureReasons = [
  "network",
  "timed_out",
  "http_status",
  "oauth_error",
  "invalid_response",
  "resource_mismatch",
  "unsupported_server",
  "browser_unavailable",
  "invalid_callback",
  "internal",
] as const;
/** Latest failed OAuth authorization of one server; process-local Host fact. */
export type McpAuthorizationFailure = {
  step: (typeof mcpAuthorizationFailureSteps)[number];
  reason: (typeof mcpAuthorizationFailureReasons)[number];
  httpStatus: number | null;
  /** RFC 6749 `error` returned by the remote server. */
  error: string | null;
  /** Remote `error_description`, bounded and free of control characters. */
  errorDescription: string | null;
};
export type McpSecretSlot =
  | {
      kind: "stdio_environment" | "http_header" | "installation_credential";
      name: string;
    }
  | {
      kind: "oauth_client_secret";
    };
export type McpStdioConnectionInput = {
  displayName: string;
  negotiation: "automatic" | "modern_only" | "compat_only";
  timeoutMs: number;
  command: string;
  arguments: string[];
  cwd: string | null;
  environmentNames: string[];
};
export type McpHttpConnectionInput = {
  displayName: string;
  negotiation: "automatic" | "modern_only" | "compat_only";
  timeoutMs: number;
  endpoint: string;
  sensitiveEndpoint?: boolean;
  authMode: "none" | "static" | "oauth";
  headerNames: string[];
  registration:
    | null
    | {
        kind: "automatic";
      }
    | {
        kind: "pre_registered";
        clientId: string;
        tokenEndpointAuthMethod:
          "none" | "client_secret_basic" | "client_secret_post";
      };
};
export type McpManagementView = {
  availability: (typeof mcpAvailabilities)[number];
  managementHealth: (typeof mcpManagementHealthValues)[number];
  operation: "idle" | "saving" | "refreshing";
  configurationApply: (typeof mcpConfigurationApplyValues)[number];
  authorizationOperation:
    | {
        kind: "idle";
      }
    | {
        kind: (typeof mcpAuthorizationPhaseValues)[number];
        serverId: string;
        operationId: string;
      };
  desiredGeneration: string | null;
  runtimeAlignment: (typeof mcpRuntimeAlignmentValues)[number];
  redacted: boolean;
  retainedMemberCount: number;
  applyFailureCount: number;
  runtimeUncertain: boolean;
  runtimeTimeoutLimitMs: number;
  closeWarning: { serverId: string; serial: string } | null;
  servers: {
    id: string;
    displayName: string;
    namespace: string;
    transport: "stdio" | "streamable_http";
    authMode: "none" | "static" | "oauth";
    negotiation: "automatic" | "modern_only" | "compat_only";
    timeoutMs: number;
    connection:
      | null
      | {
          kind: "stdio";
          command: string;
          arguments: string[];
          cwd: string | null;
          environment: {
            name: string;
            status: "missing" | "set";
          }[];
        }
      | {
          kind: "streamable_http";
          endpoint: string;
          sensitiveEndpoint?: boolean;
          headers: {
            name: string;
            status: "missing" | "set";
          }[];
          registrationKind: "none" | "automatic" | "pre_registered";
          clientId: string | null;
          tokenEndpointAuthMethod:
            "none" | "client_secret_basic" | "client_secret_post" | null;
          clientSecretStatus: "not_required" | "missing" | "set";
        };
    approvalStatus: "unapproved" | "approved";
    authorizationStatus: (typeof mcpAuthorizationStatusValues)[number];
    canAuthorize: boolean;
    taskReferenceCount: number;
    applyStatus: (typeof mcpApplyStatusValues)[number];
    desiredEnabled: boolean;
    runtimeStatus: (typeof mcpRuntimeStatusValues)[number];
    /** Automatic reconnection of a `disconnected` server; null otherwise. */
    connectionRecovery: (typeof mcpConnectionRecoveryValues)[number] | null;
    newTaskAccess: (typeof mcpNewTaskAccessValues)[number];
    diagnostic: (typeof mcpDiagnosticValues)[number] | null;
    /**
     * The last connection test of this server in this process: a fact of
     * its own, never the row's status. A failed test carries the reason
     * code a row gives the same fact, and the failing HTTP status when one
     * was observed; `unavailable` is a test that could not run.
     */
    connectionTest: {
      status: "untested" | "testing" | "connected" | "failed" | "unavailable";
      toolCount: number;
      issueCount: number;
      diagnostic: (typeof mcpDiagnosticValues)[number] | null;
      httpStatus: number | null;
    };
    authorizationFailure: McpAuthorizationFailure | null;
    tools: {
      name: string;
      discovered: boolean;
      desiredAllowed: boolean;
      availableToNewTasks: boolean;
    }[];
  }[];
};
export type McpMutationResult = {
  outcome:
    | "unchanged"
    | "saved"
    | "saved_recovery_required"
    | "stale_generation"
    | "rejected"
    | "indeterminate"
    | "busy"
    | "cancelled"
    | "capability_unavailable";
  desiredGeneration: string | null;
};
export type McpCreateResult = McpMutationResult & { serverId: string | null };
export const officeComponentPhases = [
  "not_installed",
  "downloading",
  "verifying",
  "installing",
  "ready",
  "cancelled",
  "failed",
  "repair_required",
] as const;
export type OfficeComponentPhase = (typeof officeComponentPhases)[number];
export const officeComponentFailures = [
  "network",
  "checksum",
  "archive",
  "no_space",
  "storage",
  "imports",
  "blocked",
  "timeout",
] as const;
export type OfficeComponentFailure = (typeof officeComponentFailures)[number];
export const officeComponentActions = ["install", "repair", "cancel"] as const;
export type OfficeComponentAction = (typeof officeComponentActions)[number];
/**
 * The managed Office Python component, `context.officeComponent`. `actions`
 * are what the Host offers a Task's card; the card shows nothing else.
 */
export type OfficeComponentView = {
  phase: OfficeComponentPhase;
  reason: OfficeComponentFailure | null;
  revision: number;
  version: string;
  python: string;
  bytes: string;
  installedBytes: string;
  received: string;
  /** How far a cancelled job got; null in every other phase. */
  cancelledStage: "downloading" | "verifying" | "installing" | null;
  actions: OfficeComponentAction[];
};
/**
 * The call a Task's Run waits with, `taskPage.officeRequest`: whose card it
 * is and whether the user may do without the download now. A Run that asks
 * again asks under a new `requestId`.
 */
export type OfficeRequestView = {
  runId: string;
  requestId: string;
  canDecline: boolean;
};
export type OfficeAnswerAction = OfficeComponentAction | "decline";
export type OfficeAnswerResult = { accepted: boolean };
export const mcpInstallationPhases = [
  "preparing",
  "needs_credentials",
  "needs_oauth",
  "connecting",
  "ready",
  "no_tools",
  "failed",
  "cancelled",
  "cancelling",
] as const;
export const mcpInstallationFailures = [
  "invalid_request",
  "configuration_changed",
  "connection_failed",
  "authorization_failed",
  "storage_failed",
  "timeout",
] as const;
export type McpInstallationOperation = {
  serverId: string;
  taskId: string;
  runId: string;
  revision: string;
  desiredGeneration: string;
  displayName: string;
  phase: (typeof mcpInstallationPhases)[number];
  failure: (typeof mcpInstallationFailures)[number] | null;
  /** Present only when `failure` is `authorization_failed`. */
  authorizationFailure: McpAuthorizationFailure | null;
  /** An HTTP server's origin; null for STDIO. */
  targetOrigin: string | null;
  /** A STDIO server's executable; null for HTTP. */
  command: string | null;
  canCancel: boolean;
  missingCredentials: string[];
};
/**
 * A connector by the MCP namespace its tool calls carry, on every page. One
 * whose name cannot be shown is left out.
 */
export type McpConnector = { namespace: string; displayName: string };
export type McpInstallation = {
  operations: McpInstallationOperation[];
  /** A ManageMcp request of that Run that MetaWork did not carry out. */
  notice: { taskId: string; runId: string; action: "add" | "remove" } | null;
};
export type McpAuthorizationResult = {
  outcome:
    | "started"
    | "busy"
    | "rejected"
    | "stale_generation"
    | "capability_unavailable";
  operationId: string | null;
};
export type McpAuthorizationCancelResult = {
  outcome:
    | "cancelled"
    | "saved"
    | "saved_recovery_required"
    | "rejected"
    | "indeterminate"
    | "capability_unavailable";
};
export type McpRefreshResult = {
  outcome: "started" | "busy" | "unavailable" | "shutting_down" | "rejected";
};
export type McpConfigurationApplyResult = {
  outcome: "started" | "busy" | "unavailable" | "rejected";
};
export type McpHttpDraftProbeResult =
  | { outcome: "redirected"; endpoint: string }
  | {
      outcome:
        | "connected"
        | "failed"
        | "authentication_required"
        | "access_denied"
        | "oauth_automatic"
        | "oauth_existing"
        | "busy"
        | "rejected"
        | "unavailable";
    };

export type McpHttpDraftHeader = { name: string; value: string };
export type McpHttpDraftAddResult =
  McpCreateResult | { outcome: "failed" | "busy" | "unavailable" };

export type McpConnectionTestResult = {
  outcome:
    | "started"
    | "busy"
    | "stale_generation"
    | "needs_authentication"
    | "rejected"
    | "unavailable";
};
export type TaskPinnedResult =
  | { applied: true; taskId: string; pinned: boolean; reason: null }
  | {
      applied: false;
      taskId: string;
      pinned: null;
      reason: "task_missing" | "task_unavailable" | "shutting_down";
    };
export type ProjectPinResult = {
  accepted: boolean;
  workspaceId: string;
  reason:
    | "workspace_unavailable"
    | "workspace_changed"
    | "workspace_removing"
    | "capacity_reached"
    | null;
};
export type TaskProjectResult =
  | { applied: true; taskId: string; projectId: string | null; reason: null }
  | {
      applied: false;
      taskId: string;
      projectId: null;
      reason:
        | "task_missing"
        | "task_unavailable"
        | "project_unavailable"
        | "shutting_down";
    };

export type HandoffSource = {
  binding: string;
  account: string;
  referenced: string;
  canonical: string;
};
export type HandoffCreate = {
  source: HandoffSource;
  storeId: string;
  operationId: string;
};
export type HandoffSessions = {
  storeId: string;
  sessions: { taskId: string; preferred: boolean }[];
};

export type TaskCreateReason =
  | "handoff_changed"
  | "history_unavailable"
  | "project_unavailable"
  | "execution_unavailable"
  | "schedule_persistence_unavailable"
  | "schedule_persistence_failed"
  | "schedule_persistence_outcome_unknown"
  | "workspace_changed"
  | "workspace_unavailable"
  | "workspace_removing"
  | "catalog_loading"
  | "catalog_unavailable"
  | "model_selection_changed"
  | "stale_catalog"
  | "capacity_reached"
  | "session_releasing"
  | "session_capacity"
  | "session_close_failed"
  | "shutting_down";
export type TaskCreateResult =
  | {
      accepted: true;
      existing?: true;
      projectId: string | null;
      taskId: string;
      bindingEpoch: string;
      /** Null while the Task has no Session, so nothing is known of it yet. */
      mcpAuthority: TaskMcpAuthority | null;
      reason: null;
    }
  | {
      accepted: false;
      projectId: null;
      taskId: null;
      bindingEpoch: null;
      mcpAuthority: null;
      reason: TaskCreateReason;
      blockingTaskId?: string;
    };
export type TaskWorkspaceIntent =
  | {
      kind: "automatic";
    }
  | {
      kind: "manual";
      workspaceId: string;
      expectedWorkspaceEpoch: string;
      ensureProjectEntry?: boolean;
    };
export type NewTaskModelSelectionIntent = {
  targetModelRef: ModelRef;
  expectedSourceGeneration: string;
  expectedCatalogGeneration: string;
};
export type TaskRunReason =
  | "binding_changed"
  | "binding_unavailable"
  | "task_unavailable"
  | "task_busy"
  | "workspace_unavailable"
  | "workspace_changed"
  | "workspace_removing"
  | "catalog_loading"
  | "catalog_unavailable"
  | "stale_catalog"
  | "skill_not_found"
  | "skill_unavailable"
  | "invalid_skill_arguments"
  | "missing_instruction"
  | "unsupported_attachment"
  | "mcp_update_failed"
  | "capacity_reached"
  | "shutting_down";
export type TaskRunResult =
  | {
      accepted: true;
      taskId: string;
      runId: string;
      reason: null;
    }
  | {
      accepted: false;
      taskId: string;
      runId: null;
      reason: TaskRunReason;
    };
export type TaskCompletionSeenResult = {
  taskId: string;
  runId: string;
  marked: boolean;
};
export const taskApprovalModeReasons = [
  "task_not_found",
  "stale_binding",
  "stale_revision",
  "busy",
  "task_closed",
  "unsupported_interaction",
  "unavailable",
  "revision_exhausted",
  "review_exhausted",
  "shutting_down",
] as const;
export type TaskApprovalModeReason = (typeof taskApprovalModeReasons)[number];
export type TaskApprovalModeResult =
  | {
      accepted: true;
      taskId: string;
      approvalRevision: string;
      reason: null;
    }
  | {
      accepted: false;
      taskId: string;
      approvalRevision: null;
      reason: TaskApprovalModeReason;
    };
export type TaskModelSelectionReason =
  | "persistence_unavailable"
  | "persistence_failed"
  | "persistence_outcome_unknown"
  | "model_changed"
  | "model_selection_changed"
  | "task_unavailable"
  | "task_busy"
  /** The history was still being saved when the choice had waited its limit. */
  | "history_busy"
  | "history_unconfirmed"
  | "approval_mode_changing"
  | "shutting_down"
  | "capacity_reached";
export type TaskModelSelectionResult =
  | {
      accepted: true;
      taskId: string;
      selectionRevision: string;
      reason: null;
    }
  | {
      accepted: false;
      taskId: string;
      selectionRevision: null;
      reason: TaskModelSelectionReason;
    };
export type TaskReasoningEffortResult =
  | { accepted: true; taskId: string; reason: null }
  | { accepted: false; taskId: string; reason: TaskModelSelectionReason };
export type TaskCompactReason =
  | "binding_changed"
  | "binding_unavailable"
  | "task_unavailable"
  | "task_busy"
  | "no_history"
  | "capacity_reached"
  | "shutting_down";
export type TaskCompactResult =
  | {
      accepted: true;
      taskId: string;
      operationId: string;
      reason: null;
    }
  | {
      accepted: false;
      taskId: string;
      operationId: null;
      reason: TaskCompactReason;
    };
export type TaskRestoreReason =
  | "binding_changed"
  | "task_unavailable"
  | "recovery_unavailable"
  | "capacity_reached"
  | "session_releasing"
  | "session_capacity"
  | "session_close_failed"
  | "shutting_down";
export type TaskRestoreResult =
  | {
      accepted: true;
      taskId: string;
      attemptId: string;
      reason: null;
    }
  | {
      accepted: false;
      taskId: string;
      attemptId: null;
      reason: TaskRestoreReason;
      blockingTaskId?: string;
    };
export type CatalogRefreshReason =
  | "workspace_changed"
  | "binding_changed"
  | "workspace_unavailable"
  | "workspace_removing"
  | "task_unavailable"
  | "task_busy"
  | "catalog_loading"
  | "catalog_unavailable"
  | "capacity_reached"
  | "shutting_down";
export type CatalogRefreshResult<Identity extends "workspaceId" | "taskId"> = {
  accepted: boolean;
  reason: CatalogRefreshReason | null;
} & Record<Identity, string>;
export type SkillCatalogRefreshResult = {
  accepted: boolean;
  reason: CatalogRefreshReason | null;
};
export type HostSignal = {
  sequence: number;
};
export type WorkspaceChoice =
  | {
      selected: false;
    }
  | {
      selected: true;
      workspaceId: string;
    };
export type SkillImportScope =
  | { kind: "personal"; workspaceId: null; workspaceEpoch: null }
  | { kind: "project"; workspaceId: string; workspaceEpoch: string };
export type SkillImportTarget =
  | { kind: "personal" }
  | { kind: "project"; workspaceId: string; workspaceEpoch: string }
  | { kind: "reimport"; installId: string };
export const skillImportEffects = [
  "create",
  "update",
  "replace_directory",
] as const;
export type SkillImportEffect = (typeof skillImportEffects)[number];
export const skillMutationReasons = [
  "invalid_scope",
  "invalid_preview",
  "source_unavailable",
  "definition_missing",
  "multiple_definitions",
  "invalid_layout",
  "invalid_definition",
  "invalid_path",
  "unsupported_entry",
  "archive_corrupt",
  "too_large",
  "source_changed",
  "target_changed",
  "asset_unavailable",
  "state_changed",
  "target_exists",
  "busy",
  "catalog_loading",
  "workspace_changed",
  "workspace_unavailable",
  "capacity_reached",
  "shutting_down",
  "local_storage_failed",
  "outcome_unknown",
] as const;
export type SkillMutationReason = (typeof skillMutationReasons)[number];
export type SkillImportPreview =
  | { status: "cancelled" }
  | { status: "rejected"; reason: SkillMutationReason }
  | {
      status: "prepared";
      previewId: string;
      operationId: string;
      preparationRevision: string;
      sourceKind: "local_package" | "local_directory";
      scope: SkillImportScope;
      effect: SkillImportEffect;
      installId: string | null;
      invocationName: string;
      displayName: string;
      description: string;
      definition: string;
      fileCount: number;
      totalBytes: number;
      blocker: SkillMutationReason | null;
    };
export const skillImportPhases = [
  "prepared",
  "pending_verification",
  "ready",
  "rolled_back",
  "recovery_required",
  "rejected",
  "cancelled",
  "outcome_unknown",
] as const;
export type SkillImportOperation = {
  id: string;
  preparationRevision: string;
  effect: SkillImportEffect;
  phase: (typeof skillImportPhases)[number];
  scope: SkillImportScope;
  installId: string | null;
  invocationName: string;
  reason: SkillMutationReason | null;
  canConfirm: boolean;
  canDiscard: boolean;
  blocker: SkillMutationReason | null;
};
export type SkillMutationResult =
  | {
      accepted: true;
      installId: string;
      verificationPending: boolean;
      reason: null;
    }
  | {
      accepted: false;
      installId: null;
      verificationPending: false;
      reason: SkillMutationReason;
    };
export type SkillEnablementResult =
  | {
      applied: true;
      selectionRevision: string;
      reason: null;
    }
  | {
      applied: false;
      selectionRevision: null;
      reason: SkillMutationReason;
    };
export type SkillExportResult =
  | {
      exported: true;
      fileName: string;
      reason: null;
    }
  | {
      exported: false;
      fileName: null;
      reason: string;
    };
export type SkillDetailResult =
  | {
      available: true;
      definition: string;
      fileCount: number;
      totalBytes: number;
      reason: null;
    }
  | {
      available: false;
      definition: null;
      fileCount: 0;
      totalBytes: 0;
      reason: string;
    };
export type UiResponsePayload = {
  kind: "permission";
  permission: PermissionChoice;
};
