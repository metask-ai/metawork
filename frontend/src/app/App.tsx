import { WorkbenchNavigationItem } from "./WorkbenchNavigationItem.tsx";
import { PluginNavigation, PluginLoadingPage } from "./PluginNavigation.tsx";
import {
  localReadingAnchor,
  type LocalReadingInput,
} from "../features/tasks/assistant-output.ts";
import {
  workspaceConversationFile,
  type ConversationFile,
} from "../features/composer/conversation-files.ts";
import {
  conversationFileReferable,
  conversationFiles,
} from "./conversation-files.ts";
import { notificationTextRegistration } from "../features/tasks/notification-text.ts";
import {
  SkillMessageBody,
  UserInputMessage,
} from "../features/tasks/UserInputMessage.tsx";
import {
  FileMenuProvider,
  type FileMenuHandler,
} from "../components/FileMenu.tsx";
import {
  performFileMenuAction,
  type FileReferenceResult,
} from "../features/tasks/reply-files.ts";
import {
  historyProgress,
  earlierHistoryGoal,
  narrowHistoryGoals,
  type HistoryGoal,
} from "../stores/history.ts";
import { Message } from "../components/ai/Message.tsx";
import { InboxHandoffProvider } from "../features/inbox/InboxHandoff.tsx";
import {
  handoffDraftKey,
  handoffRecord,
  matchingDrafts,
  newHandoffDraft,
  restoredHandoffDraft,
  type HandoffDraft,
} from "../features/inbox/handoff-drafts.ts";
import type { WireOriginalMessage } from "../contracts/drafts.ts";
import { useHostDrafts } from "./host-drafts.ts";
import type {
  HandoffSource,
  InboxMessage,
  InboxTaskView,
} from "../contracts/contracts.ts";
import { newComposerOperationId } from "../features/composer/drafts.ts";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useReducer,
  useRef,
  useState,
  type SetStateAction,
} from "react";
import { AppShell } from "./AppShell.tsx";
import {
  TaskStopFeedbackController,
  type TaskStopFeedback,
} from "./task-stop-feedback.ts";
import {
  documentHasAttention,
  subscribeDocumentAttention,
} from "./document-attention.ts";
import { useCompletionReceipt } from "../features/tasks/hooks/completion-receipt.ts";
import {
  TaskListProvider,
  useTaskList,
} from "../features/tasks/hooks/task-list.ts";
import { TaskArchiveNotice } from "../features/tasks/TaskArchiveNotice.tsx";
import { TaskDeleteDialog } from "../features/tasks/TaskDeleteDialog.tsx";
import { TaskHistoryRecovery } from "../features/tasks/TaskHistoryRecovery.tsx";
import { TaskProjectFeedback } from "../features/tasks/TaskProjectFeedback.tsx";
import { TaskRenameDialog } from "../features/tasks/TaskRenameDialog.tsx";
import {
  attentionStatus,
  clearSecurityFeedback,
  dismissFeedback,
  observeFeedback,
  quietStatus,
  resetFeedback,
  selectCommandBarFeedback,
  type ShellStatus,
  type StatusAudience,
} from "../stores/feedback-state.ts";
import { feedbackStore } from "../stores/feedback.ts";
import { feedbackWriter } from "../stores/feedback-writer.ts";
import { useStore } from "../stores/react/use-store.ts";
import {
  connectionFailurePresentation,
  connectionStatus,
} from "./connection-status.ts";
import { Icon } from "../components/ui/Icon.tsx";
import { FeedbackNotice } from "../components/ui/FeedbackNotice.tsx";
import { DiagnosticDisclosure } from "../components/ui/DiagnosticDisclosure.tsx";
import { Button } from "../components/ui/button.tsx";
import { Tooltip } from "../components/ui/tooltip.tsx";
import { AccountIdentity } from "../features/account/AccountIdentity.tsx";
import { ConnectionFailureScreen } from "../features/connection/ConnectionFailureScreen.tsx";
import { useFeedbackReports } from "../features/feedback/FeedbackReports.tsx";
import {
  useAccountCommands,
  useUpdateControls,
} from "../features/account/hooks.ts";
import { Settings } from "./settings/Settings.tsx";
import {
  LegacyImportNotice,
  LegacyImportSettingsRow,
  useLegacyImport,
} from "../features/legacy-import/LegacyImport.tsx";
import { useApprovals } from "../features/approvals/hooks.ts";
import {
  ApprovalModeMenu,
  NewTaskApprovalModeMenu,
} from "../features/approvals/ApprovalModeMenu.tsx";
import { ComposerFooter } from "../features/composer/ComposerFooter.tsx";
import { automaticWorkspaceOptionId } from "../features/composer/WorkspaceContextSelector.tsx";
import { createTaskInputHistoryReader } from "../features/composer/input-history.ts";
import { ApprovalPanel } from "../features/approvals/ApprovalPanel.tsx";
import { GlobalSearch } from "../features/search/GlobalSearch.tsx";
import { useGlobalSearch } from "../features/search/useGlobalSearch.ts";
import {
  useSkillCatalogRefresh,
  useSkillScope,
} from "../features/skills/hooks.ts";
import { SkillReadFailure } from "../features/skills/SkillReadFailure.tsx";
import { SkillsManagement } from "../features/skills/SkillsManagement.tsx";
import { McpManagement } from "../features/mcp/McpManagement.tsx";
import {
  InboxMain,
  InboxSidebar,
  MessageNavigationItem,
  inboxUnread,
  useInbox,
} from "../features/inbox/MessageInbox.tsx";
import { McpRunInstallations } from "../features/mcp/McpRunInstallations.tsx";
import { AddProjectNotice } from "../features/workspaces/AddProjectNotice.tsx";
import { ProjectHeading } from "../features/workspaces/ProjectHeading.tsx";
import { TaskWorkspaceDirectory } from "../features/workspaces/TaskWorkspaceDirectory.tsx";
import { useWorkspaceChoices } from "../features/workspaces/hooks.ts";
import { ScheduledTasks } from "../features/scheduled-tasks/ScheduledTasks.tsx";
import { TaskInformation } from "../features/tasks/TaskInformation.tsx";
import { ConversationContext } from "../features/composer/ConversationContext.tsx";
import { RunOutputs } from "../features/tasks/RunOutputs.tsx";
import { useTaskPanel } from "../features/task-panel/hooks.ts";
import { TaskSidePanel } from "../features/task-panel/TaskSidePanel.tsx";
import {
  MediaLightbox,
  type MediaViewerTarget,
} from "../components/MediaLightbox.tsx";
import { TaskList } from "../features/tasks/TaskList.tsx";
import { TaskWorkspace } from "../features/tasks/NewTaskView.tsx";
import {
  TaskContent,
  createTaskReadingMemory,
  taskProblemRequest,
} from "../features/tasks/TaskContent.tsx";
import {
  useNewTaskDrafts,
  useTaskDrafts,
} from "../features/composer/useTaskDrafts.ts";
import {
  newTaskDraftStorageId,
  prepareRetryDraft,
  appendHandoffQuote,
  remainingAttachmentFiles,
  unscopedNewTaskDraftId,
} from "../features/composer/drafts.ts";
import {
  maxLocalTaskSubmissions,
  TaskSubmissionSession,
  taskHasSubmission,
} from "../features/composer/submitTaskInstruction.ts";
import {
  modelDisplayLabel,
  newTaskModelSelectionState,
} from "../stores/new-task-model-selection.ts";
import {
  composerDraftHasContent,
  composerDraftText,
  draftWithSkillCandidate,
  resolveSlashCandidates,
  composerDraftToRunInput,
  composerDraftWithinLimits,
  draftSkillSelection,
  draftWithAttachments,
  draftWithoutAttachments,
  emptyComposerDraft,
  isSkillDraftCurrent,
  maxSkillArguments,
  resolveSlashCommandStates,
  reconcileSkillDraft,
  runInputSkill,
  type ComposerDraft,
  type ComposerSkillSelection,
  type SlashCommandName,
  type SlashCommandState,
} from "../features/composer/slash.ts";
import {
  BridgeCommandTimeoutError,
  RendererBridgeContractError,
} from "../services/client.ts";
import {
  useHostClient,
  useHostConnection,
  useHostSession,
} from "../services/react/host.tsx";
import {
  useHostCommand,
  useHostCommandPending,
  useHostCommandsPending,
} from "../services/react/host-command.ts";
import { snapshotStore } from "../stores/snapshot.ts";
import { snapshotWriter } from "../stores/snapshot-writer.ts";
import { AppProvider } from "./provider.tsx";
import {
  AttachmentCleanupError,
  type AttachmentAddOperation,
  type AddSource,
  type AddView,
} from "../services/attachment-receive.ts";
import type {
  TaskCreateReason,
  TaskCompactReason,
  TaskRestoreReason,
  RunInputView,
  RunInputSkillView,
  TaskRunReason,
  SendInputReason,
  TaskModelSelectionReason,
  TaskModelSelectionAvailability,
  ModelRef,
  WorkspaceView,
  FileTarget,
  ApprovalMode,
  AppSnapshot,
} from "../contracts/contracts.ts";
import { useI18n, type MessageId } from "../i18n/context.ts";
import {
  selectActiveTask,
  orderedProjects,
  pendingInputContinuation,
  taskDisplayState,
} from "../stores/selectors.ts";
import { initialAppState, appReducer } from "../stores/store.ts";
import { navigableTasks, selectableTask } from "../stores/task-visibility.ts";
import { navigationStore } from "../stores/navigation.ts";
import { NavigationProvider } from "../stores/react/navigation.ts";
import { useNavigation } from "./navigation.ts";
import { modelOptionId } from "../stores/new-task-model-selection.ts";
import {
  taskModelCandidates,
  taskModelSelectionPolicy,
} from "./task-model-selection.ts";
import { AttachmentRemovalCoordinator } from "./attachment-removal.ts";
import {
  metaskAdmission,
  type ModelSetupAction,
} from "../stores/model-setup.ts";
import { QuickModelDialog } from "../features/models/QuickModelDialog.tsx";
import {
  ModelSetupDialog,
  ModelSetupNotices,
  modelSetupMessage,
} from "../features/models/ModelSetup.tsx";
import {
  useModelConfiguration,
  useModelSetup,
  useReasoningEffort,
} from "../features/models/hooks.ts";
import { useHostSettings } from "./host-settings.ts";
function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}
function taskModelSelectionMessageId(
  availability: TaskModelSelectionAvailability | undefined,
): MessageId {
  switch (availability) {
    case "available":
      return "settings.task_model_help";
    case "catalog_loading":
      return "settings.task_model_catalog_loading";
    case "catalog_unavailable":
      return "settings.task_model_catalog_unavailable";
    case "task_unavailable":
    default:
      return "settings.task_model_task_unavailable";
  }
}
type MutationReason =
  | TaskCreateReason
  | TaskCompactReason
  | TaskRestoreReason
  | TaskRunReason
  | SendInputReason
  | TaskModelSelectionReason;
function mutationReasonMessageId(reason: MutationReason): MessageId {
  return `mutation.reason.${reason}`;
}
type LocalTaskSubmission = {
  anchor: LocalReadingInput["anchor"];
  operationId: string;
  taskId: string | null;
  scope: string;
  generation: string;
  draft: ComposerDraft;
  state: "submitting" | "accepted" | "unknown" | "failed" | "cancelled";
  reason?: MutationReason;
  blockingTaskId?: string;
  reusableDraft?: boolean;
  inputSize?: import("../contracts/contracts.ts").InputSizeLimit;
};

function handoffInput(
  draft: ComposerDraft,
  originalMessage?: WireOriginalMessage,
) {
  if (!originalMessage?.included) return draft;
  const result = appendHandoffQuote(draft, originalMessage.quote);
  return result.kind === "prepared" ? result.draft : null;
}

export default function App() {
  return (
    <AppProvider>
      <AppContent />
    </AppProvider>
  );
}

function AppContent() {
  const { locale, t } = useI18n();
  const inputRetryActions = useRef(new Set<string>());
  const [appState, dispatchApp] = useReducer(appReducer, initialAppState);
  // Where the person is (stores/navigation.ts). The navigation below writes
  // it, never while rendering.
  const {
    place: { route, settingsOpen, searchOpen },
    settingsFocus,
  } = useStore(navigationStore);
  const inboxAvailable = appState.snapshot.inbox.state !== "unavailable";
  const inboxOpen = route === "inbox";
  const searchButton = useRef<HTMLButtonElement>(null);
  const taskStage = useRef<HTMLElement>(null);
  const [taskStageExposed, setTaskStageExposed] = useState(false);
  const [documentAttention, setDocumentAttention] = useState(() =>
    typeof document === "undefined" ? false : documentHasAttention(document),
  );

  // The search of the plugin pages, which Skills and MCP share.
  const [pluginQuery, setPluginQuery] = useState("");
  const statuses = useStore(feedbackStore);
  const [stopFeedback, setStopFeedback] = useState<TaskStopFeedback[]>([]);
  const stopFeedbackController = useRef(
    new TaskStopFeedbackController(setStopFeedback),
  );
  // The account's operations and their feedback; other features observe
  // them in flight through the shared keys.
  const account = useAccountCommands(feedbackWriter.update);
  const accountBusy = useHostCommandPending("account");
  const accountCancelBusy = useHostCommandPending("account.cancel");
  // A directory choice or Add project in flight holds the new task's draft:
  // it can be neither sent nor moved to another directory or model.
  const workspaceChoosing = useHostCommandPending("workspace.choose");
  const workspaceChoices = useWorkspaceChoices();
  const updateControls = useUpdateControls();
  // The model configuration commands: user-added models, the catalog
  // refresh, the reset. The models feature runs them under the shared key
  // `models.configuration`, which the Settings page observes.
  const modelConfiguration = useModelConfiguration(feedbackWriter);
  const [newTaskApprovalOverride, setNewTaskApprovalOverride] =
    useState<ApprovalMode | null>(null);
  const [newTaskRequestedModel, setNewTaskRequestedModel] =
    useState<ModelRef | null>(null);
  const [handoffId, setHandoffId] = useState<string | null>(null);
  const [handoffNotice, setHandoffNotice] = useState<MessageId | null>(null);
  const handoffRequest = useRef<string | null>(null);
  const [handoffBusy, setHandoffBusy] = useState(false);
  const composerCatalogRefreshPending = useRef(new Set<string>());
  const [attachmentView, setAttachmentView] = useState<AddView | null>(null);
  const [attachmentRemoving, setAttachmentRemoving] = useState(false);
  const attachmentRemoval = useRef(
    new AttachmentRemovalCoordinator(setAttachmentRemoving),
  );
  const attachmentBusy = attachmentView !== null || attachmentRemoving;
  const referenceCheck = useRef<AbortController | null>(null);
  const [checkingReferences, setCheckingReferences] = useState(false);
  const [attachmentError, setAttachmentErrorState] = useState<string | null>(
    null,
  );
  /// Counts each reason the Composer was given to show, so an action that
  /// added through it can tell whether its failure was already explained.
  const attachmentErrorReports = useRef(0);
  const setAttachmentError = useCallback(
    (value: SetStateAction<string | null>) => {
      if (typeof value === "string") attachmentErrorReports.current += 1;
      setAttachmentErrorState(value);
    },
    [],
  );
  const [attachmentViewer, setAttachmentViewer] = useState<MediaViewerTarget<
    import("../contracts/contracts.ts").MediaTarget
  > | null>(null);
  const attachmentViewerOpener = useRef<HTMLButtonElement | null>(null);
  const attachmentBusyRef = useRef(false);
  const attachmentOperation = useRef<{
    cancelled: boolean;
    add: AttachmentAddOperation;
    scope: string;
    pendingFiles: { name: string; size?: number }[];
  } | null>(null);
  const droppedAttachmentHandlerRef = useRef<(paths: string[]) => void>(
    () => undefined,
  );
  const [cancelPending, setCancelPending] = useState<Record<string, true>>({});
  // A Task's operations hold `task:<id>` (plan §6, D4), one at a time
  // whichever feature starts them: the Task list's rename, archive and
  // delete, the Task's model choice and its compaction. Each holds it
  // through the committed view it waits for.
  const taskOperation = useHostCommand({ exclusive: true });
  const taskOperationPending = useHostCommandsPending();
  const reasoningEffort = useReasoningEffort();
  const {
    generation: bridgeGeneration,
    ready: bridgeReady,
    viewSyncFailed,
    unavailable: bridgeUnavailable,
    retrying: connectionBusy,
    refresh: refreshSnapshot,
    retry: retryViewSynchronization,
  } = useHostSession();
  const hostConnection = useHostConnection();
  // The generation now, owned by the Host session, for the continuations
  // here that still compare it after an await; useHostCommand takes them
  // over as their features move.
  const bridgeGenerationRef = hostConnection.generation;
  // The Tasks' approvals: the mode change and the answer to a permission
  // request. Called after useAccountCommands: the snapshot store calls
  // their listeners in that order, the order of the acceptance hub.
  const approvals = useApprovals(feedbackWriter, hostConnection.generation);
  const [rootRenderBlockReason, setRootRenderBlockReason] = useState<
    "bootstrap_failed" | null
  >(null);
  const client = useHostClient();
  const hostSettings = useHostSettings(client, bridgeReady, bridgeGeneration);
  const draftStore = useHostDrafts(client, bridgeReady, bridgeGeneration);
  // Transition T4: old credentials the identity migration left for the user.
  const legacyImport = useLegacyImport(client, bridgeReady, bridgeGeneration);
  const pendingTaskDraftSource = useRef<{
    taskId: string;
    draftId: string;
    generation: string;
  } | null>(null);
  const pendingTaskDraftRetention = useRef(new Set<string>());
  // The Tasks with a stop in flight, one at a time each (the Run's own).
  const cancelPendingTasks = useRef(new Set<string>());
  const composer = useRef<HTMLTextAreaElement>(null);
  const composerModelTrigger = useRef<HTMLButtonElement>(null);
  const submissionSessions = useRef(new Map<string, TaskSubmissionSession>());
  const newTaskSubmissionInstances = useRef(new Map<string, number>());
  function releaseNewTaskSubmission(key: string) {
    const [, kind, projectKey] = key.split(":");
    if (kind !== "new-task" || !projectKey) return;
    submissionSessions.current.delete(key);
    newTaskSubmissionInstances.current.set(
      projectKey,
      (newTaskSubmissionInstances.current.get(projectKey) ?? 0) + 1,
    );
  }

  const localSubmissionSequence = useRef(0);
  const [localSubmissions, setLocalSubmissions] = useState<
    LocalTaskSubmission[]
  >([]);
  const localSubmissionsRef = useRef(localSubmissions);
  localSubmissionsRef.current = localSubmissions;
  const submissionReconciliation = useRef<{
    running: boolean;
    pending: { snapshot: AppSnapshot; generation: string } | null;
    attempted: Map<string, string>;
    confirmed: Map<string, string>;
  }>({
    running: false,
    pending: null,
    attempted: new Map(),
    confirmed: new Map(),
  });
  function reconcileSubmissionProjection(
    next: AppSnapshot,
    generation: string,
  ) {
    const queue = submissionReconciliation.current;
    queue.pending = { snapshot: next, generation };
    if (queue.running) return;
    queue.running = true;
    void (async () => {
      try {
        while (queue.pending) {
          const request = queue.pending;
          queue.pending = null;
          const pending = localSubmissionsRef.current;
          const ids = new Set(
            pending.flatMap((entry) =>
              entry.taskId &&
              !taskHasSubmission(
                request.snapshot.tasks.find((task) => task.id === entry.taskId),
                entry.operationId,
              ) &&
              request.snapshot.receipts.some(
                (r) =>
                  r.observed &&
                  r.taskId === entry.taskId &&
                  r.operationId === entry.operationId,
              )
                ? [entry.taskId]
                : [],
            ),
          );
          for (const id of queue.attempted.keys())
            if (!pending.some((entry) => entry.taskId === id))
              queue.attempted.delete(id);
          for (const id of queue.confirmed.keys())
            if (!pending.some((entry) => entry.operationId === id))
              queue.confirmed.delete(id);
          // An unknown result owns a local record until the Host answers it,
          // and the answer has both directions: observed proves receipt, its
          // absence proves the submission reached neither the waiting queue
          // nor this Task's execution history.
          const unanswered = new Map<string, string[]>();
          for (const entry of pending) {
            if (
              !entry.taskId ||
              entry.state !== "unknown" ||
              taskHasSubmission(
                request.snapshot.tasks.find((task) => task.id === entry.taskId),
                entry.operationId,
              ) ||
              request.snapshot.receipts.some(
                (r) =>
                  r.observed &&
                  r.taskId === entry.taskId &&
                  r.operationId === entry.operationId,
              )
            )
              continue;
            const key = `${request.generation}:${request.snapshot.securityEpoch}:${request.snapshot.revision}`;
            if (queue.confirmed.get(entry.operationId) === key) continue;
            queue.confirmed.set(entry.operationId, key);
            const queries = unanswered.get(entry.taskId);
            if (queries) queries.push(entry.operationId);
            else unanswered.set(entry.taskId, [entry.operationId]);
          }
          for (const [taskId, operationIds] of unanswered) {
            // One read at a time, at most one per submission/revision. The read
            // is issued while the record already reads unknown, so the Host
            // receives it after the submission whose reply was lost: a negative
            // answer here can never be a reply from before that loss.
            const answer = await client
              .fetchSnapshot({
                taskId,
                beforeRunId: null,
                runLimit: 1,
                management: "none",
                search: false,
                searchQuery: "",
                searchCursor: null,
                receipts: operationIds.map((operationId) => ({
                  taskId,
                  operationId,
                })),
              })
              .catch(() => null);
            if (
              !answer ||
              bridgeGenerationRef.current !== request.generation ||
              answer.securityEpoch !== request.snapshot.securityEpoch ||
              answer.securityEpoch !== snapshotStore.get()?.securityEpoch ||
              answer.historyEpoch !== request.snapshot.historyEpoch ||
              answer.historyEpoch !== snapshotStore.get()?.historyEpoch
            )
              continue;
            const unexecuted = new Set(
              operationIds.filter(
                (operationId) =>
                  !answer.receipts.some(
                    (r) =>
                      r.observed &&
                      r.taskId === taskId &&
                      r.operationId === operationId,
                  ),
              ),
            );
            if (unexecuted.size === 0) continue;
            setLocalSubmissions((entries) =>
              entries.map((entry) =>
                entry.taskId === taskId &&
                entry.state === "unknown" &&
                unexecuted.has(entry.operationId)
                  ? { ...entry, state: "failed" as const }
                  : entry,
              ),
            );
          }
          for (const taskId of ids) {
            const key = `${request.generation}:${request.snapshot.securityEpoch}:${request.snapshot.revision}`;
            if (queue.attempted.get(taskId) === key) continue;
            queue.attempted.set(taskId, key);
            let beforeRunId: string | null = null;
            const matched = new Set<string>();
            let oldestMatchedRun: string | null = null;
            try {
              // One read at a time, at most four bounded pages per Task/revision.
              for (let page = 0; page < 4; page++) {
                if (bridgeGenerationRef.current !== request.generation) break;
                const canonical = await client.fetchSnapshot({
                  taskId,
                  beforeRunId,
                  runLimit: 4,
                  management: "none",
                  search: false,
                  searchQuery: "",
                  searchCursor: null,
                  receipts: [],
                });
                if (
                  bridgeGenerationRef.current !== request.generation ||
                  canonical.securityEpoch !== request.snapshot.securityEpoch ||
                  canonical.securityEpoch !==
                    snapshotStore.get()?.securityEpoch ||
                  canonical.historyEpoch !== request.snapshot.historyEpoch ||
                  canonical.historyEpoch !== snapshotStore.get()?.historyEpoch
                )
                  break;
                const task = canonical.tasks.find((item) => item.id === taskId);
                if (!task) break;
                const visible = {
                  ...task,
                  runs: [...(canonical.historyPage?.runs ?? []), ...task.runs],
                };
                for (const entry of pending)
                  if (
                    entry.taskId === taskId &&
                    taskHasSubmission(visible, entry.operationId)
                  ) {
                    matched.add(entry.operationId);
                    const source = visible.runs.find(
                      (run) =>
                        run.submission?.operationId === entry.operationId ||
                        run.additionalInputs.some(
                          (input) => input.operationId === entry.operationId,
                        ),
                    );
                    if (
                      source &&
                      (!oldestMatchedRun ||
                        BigInt(source.id) < BigInt(oldestMatchedRun))
                    )
                      oldestMatchedRun = source.id;
                  }
                if (
                  pending
                    .filter((entry) => entry.taskId === taskId)
                    .every((entry) => matched.has(entry.operationId))
                )
                  break;
                const cursor =
                  canonical.historyPage?.nextBeforeRunId ??
                  canonical.taskPage?.nextBeforeRunId ??
                  null;
                if (!cursor || cursor === beforeRunId) break;
                beforeRunId = cursor;
              }
              if (
                matched.size &&
                bridgeGenerationRef.current === request.generation &&
                snapshotStore.get()?.securityEpoch ===
                  request.snapshot.securityEpoch &&
                snapshotStore.get()?.historyEpoch ===
                  request.snapshot.historyEpoch
              ) {
                if (activeTaskIdRef.current === taskId) {
                  if (oldestMatchedRun)
                    retainTaskHistory(taskId, oldestMatchedRun);
                  void refreshSnapshot().catch(() => undefined);
                }
                setLocalSubmissions((entries) =>
                  entries.filter(
                    (entry) =>
                      entry.taskId !== taskId ||
                      !matched.has(entry.operationId) ||
                      (activeTaskIdRef.current === taskId &&
                        !taskHasSubmission(
                          snapshotStore
                            .get()
                            ?.tasks.find((task) => task.id === taskId),
                          entry.operationId,
                        )),
                  ),
                );
              }
            } catch {
              // A failed adjunct read leaves the only display copy intact.
            }
          }
        }
      } finally {
        queue.running = false;
      }
    })();
  }
  // The feedback store's writes, under the names the call sites here use
  // until their features take them over.
  const {
    update: updateFeedbackState,
    begin: beginOperationFeedback,
    settle: settleOperationFeedback,
    observeLocal: observeLocalFeedback,
  } = feedbackWriter;
  function resetFeedbackContext() {
    stopFeedbackController.current.reset();
    taskList.startGeneration();
    submissionSessions.current.clear();
    setLocalSubmissions((entries) =>
      entries.map((entry) =>
        entry.state === "submitting" || entry.state === "accepted"
          ? { ...entry, state: "unknown" }
          : entry,
      ),
    );
    cancelPendingTasks.current.clear();
    setCancelPending({});
    updateFeedbackState(resetFeedback);
  }
  function invalidateFeedbackSecurity() {
    stopFeedbackController.current.clearDiagnostics();
    updateFeedbackState(clearSecurityFeedback);
  }
  const snapshot = appState.snapshot;
  const updateHostSettings = hostSettings.update;
  const recordAutomaticErrorReports = useCallback(
    (enabled: boolean) =>
      updateHostSettings({ automaticErrorReports: enabled }),
    [updateHostSettings],
  );
  const { controls: feedback, dialog: feedbackDialog } = useFeedbackReports(
    client,
    bridgeReady,
    snapshot.taskIndex,
    {
      enabled: hostSettings.settings?.automaticErrorReports ?? null,
      record: recordAutomaticErrorReports,
    },
  );
  const installation = snapshot.mcpInstallation;
  const secretMaxBytes = snapshot.capabilities.mcpSecretMaxBytes;
  const renderRunSupplement = useMemo(
    () =>
      installation.operations.length || installation.notice
        ? ({
            taskId,
            runId,
            disabled,
          }: {
            taskId: string;
            runId: string;
            disabled: boolean;
          }) => (
            <McpRunInstallations
              installation={installation}
              taskId={taskId}
              runId={runId}
              disabled={disabled}
              secretMaxBytes={secretMaxBytes}
            />
          )
        : undefined,
    [installation, secretMaxBytes],
  );

  const snapshotLoaded = appState.snapshotReceivedAt !== null;
  useEffect(() => {
    stopFeedbackController.current.observe(snapshot);
  }, [snapshot]);
  // The Task list's commands, dialogs, archive notice and archived rows
  // (features/tasks), provided to the views below with TaskListProvider.
  const taskList = useTaskList({
    snapshot,
    snapshotLoaded,
    feedback: feedbackWriter,
    generationNow: hostConnection.generation,
    // Navigation's own, below; called only once this render is done.
    openTask: (taskId) => navigation.openTask(taskId),
  });
  const newTaskApprovalMode =
    newTaskApprovalOverride ?? snapshot.permissions.defaultMode;
  const activeTask = useMemo(() => selectActiveTask(appState), [appState]);
  const [taskReadingMemory] = useState(createTaskReadingMemory);
  const [inputHistoryReader] = useState(createTaskInputHistoryReader);
  useEffect(() => {
    // A security epoch leaves no snapshot until the next read; reading
    // positions are ids and offsets, kept for it, not reclaimed.
    if (!snapshotLoaded) return;
    // Reclaim after TaskContent's unmount cleanup has saved its last position.
    taskReadingMemory.prune(
      new Set(snapshot.taskIndex.map((task) => task.id)),
      snapshot.taskPage?.task
        ? {
            taskId: snapshot.taskPage.task.id,
            runIds: new Set(snapshot.taskPage.runManifest.map((run) => run.id)),
          }
        : undefined,
    );
  }, [
    snapshot.taskIndex,
    snapshot.taskPage,
    snapshotLoaded,
    taskReadingMemory,
  ]);
  function retainTaskHistory(taskId: string, runId: string) {
    setHistoryRequests((goals) => {
      const previous = goals[taskId];
      return previous && BigInt(previous.oldestRunId) <= BigInt(runId)
        ? goals
        : { ...goals, [taskId]: { taskId, oldestRunId: runId } };
    });
  }
  const [historyRequests, setHistoryRequests] = useState<
    Record<string, HistoryGoal>
  >({});
  /** Ends an open-ended history request: keep what reaches `runId`, no more. */
  function releaseTaskHistory(taskId: string, runId: string) {
    setHistoryRequests((goals) =>
      goals[taskId] && BigInt(goals[taskId].oldestRunId) < BigInt(runId)
        ? { ...goals, [taskId]: { taskId, oldestRunId: runId } }
        : goals,
    );
  }
  const history = historyProgress(
    snapshot,
    appState.activeTaskId,
    historyRequests[appState.activeTaskId ?? ""] ?? null,
  );
  const historyCursor = history.beforeRunId;
  const historyLoading =
    history.loading || snapshot.scope.taskId !== appState.activeTaskId;
  const nextHistoryCursor = history.nextBeforeRunId;
  const selectedTaskSummary = snapshot.taskIndex.find(
    (task) => task.id === appState.activeTaskId,
  );
  const activeTaskIdRef = useRef<string | null>(null);
  activeTaskIdRef.current = appState.activeTaskId;
  const loadRunTools = useCallback(
    (
      taskId: string,
      runId: string,
      afterOrder: string,
      throughOrder?: string,
    ) => client.readRunProcess(taskId, runId, afterOrder, throughOrder),
    [client],
  );
  // The Task panel beside the shown Task (features/task-panel): its tabs,
  // the previews, the review of a Run's changes, the outputs and the
  // workspace file tree.
  const taskPanel = useTaskPanel({
    snapshot,
    activeTask,
    activeTaskId: appState.activeTaskId,
    retainHistory: retainTaskHistory,
  });
  const loadAttachmentThumbnail = useCallback(
    (
      target: import("../contracts/contracts.ts").MediaTarget,
      options?: import("../contracts/contracts.ts").FilePreviewLoadOptions,
    ) => client.attachmentThumbnail(target, options),
    [client],
  );
  const loadAttachmentPreview = useCallback(
    (
      target: import("../contracts/contracts.ts").MediaTarget,
      options?: import("../contracts/contracts.ts").FilePreviewLoadOptions,
    ) => client.previewAttachment(target, options),
    [client],
  );
  const loadFilePreview = useCallback(
    (
      target: FileTarget,
      options?: import("../contracts/contracts.ts").FilePreviewLoadOptions,
    ) => client.files.preview(target, options),
    [client],
  );
  const describeFile = useCallback(
    (
      target: FileTarget,
      options?: import("../contracts/contracts.ts").FilePreviewLoadOptions,
    ) => client.files.describe(target, options),
    [client],
  );
  const runFileAction = useCallback<
    import("../contracts/contracts.ts").FileActionHandler
  >(
    (target, action, signal) => client.files.action(target, action, signal),
    [client],
  );
  const projects = useMemo(
    () => orderedProjects(snapshot.workspaces),
    [snapshot.workspaces],
  );
  const initialNewTaskProjectId =
    route === "workbench"
      ? (projects.find(
          (workspace) => workspace.id === selectedTaskSummary?.projectId,
        )?.id ?? null)
      : null;
  const navigableTaskItems = useMemo(
    () => navigableTasks(snapshot),
    [snapshot],
  );
  const taskDrafts = useTaskDrafts(draftStore, appState.activeTaskId);
  const handoffDrafts = useMemo(
    () =>
      draftStore
        .handoffRecords()
        .map(({ operationId, record }) =>
          restoredHandoffDraft(
            operationId,
            draftStore.storeIdentity ?? "",
            record,
          ),
        ),
    // The store's version names every change to its records.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [draftStore, draftStore.version],
  );
  const newTaskDraftActive =
    appState.draftOpen || appState.activeTaskId === null;
  const showingNewTaskDraft = route === "workbench" && newTaskDraftActive;
  const handoff = newTaskDraftActive
    ? handoffDrafts.find(
        (d) =>
          d.operationId === handoffId &&
          d.source.account === snapshot.inbox.accountScope,
      )
    : undefined;
  const handoffLocked = Boolean(handoff?.pendingWorkspace || handoffBusy);
  const newTaskDraftId = handoff
    ? handoffDraftKey(handoff.operationId)
    : newTaskDraftStorageId(newTaskDraftActive, appState.draftProjectId);
  const newTaskDrafts = useNewTaskDrafts(draftStore, newTaskDraftId);
  const composerDraft = newTaskDraftActive
    ? newTaskDrafts.draft
    : taskDrafts.draft;
  const updateComposerDraft = newTaskDraftActive
    ? newTaskDrafts.updateDraft
    : taskDrafts.updateDraft;
  const composerDraftRef = useRef(composerDraft);
  composerDraftRef.current = composerDraft;
  const composerDraftScope = newTaskDraftActive
    ? `new-task:${newTaskDraftId ?? unscopedNewTaskDraftId}:${newTaskSubmissionInstances.current.get(newTaskDraftId ?? unscopedNewTaskDraftId) ?? 0}`
    : `task:${appState.activeTaskId ?? "missing"}`;
  const composerDraftScopeRef = useRef(composerDraftScope);
  composerDraftScopeRef.current = composerDraftScope;
  useEffect(() => {
    updateFeedbackState((current) => {
      const entries = { ...current.entries };
      let changed = false;
      for (const [key, entry] of Object.entries(entries)) {
        const staleDraft =
          (key.startsWith("workspace:selection:") ||
            key.startsWith("composer-catalog:")) &&
          !key.endsWith(`:${composerDraftScope}`);
        const audience = entry?.audience;
        const removedTask =
          snapshotLoaded &&
          entry?.local &&
          audience?.scope === "task" &&
          !snapshot.taskIndex.some((task) => task.id === audience.taskId);
        if (staleDraft || removedTask) {
          delete entries[key];
          changed = true;
        }
      }
      return changed ? { ...current, entries } : current;
    });
  }, [composerDraftScope, snapshot.taskIndex, snapshotLoaded]);
  feedbackWriter.setContext({
    taskId: newTaskDraftActive ? null : (activeTask?.id ?? null),
    scope: composerDraftScope,
    route,
    settingsOpen,
  });
  const attachmentAudience = useRef({
    scope: composerDraftScope,
    generation: bridgeGeneration,
    route,
    settingsOpen,
    searchOpen,
  });
  const audience = attachmentAudience.current;
  if (
    audience.scope !== composerDraftScope ||
    audience.generation !== bridgeGeneration ||
    audience.route !== route ||
    audience.settingsOpen !== settingsOpen ||
    audience.searchOpen !== searchOpen
  )
    attachmentAudience.current = {
      scope: composerDraftScope,
      generation: bridgeGeneration,
      route,
      settingsOpen,
      searchOpen,
    };
  useLayoutEffect(() => {
    attachmentRemoval.current.resetGeneration(bridgeGeneration);
  }, [bridgeGeneration]);
  useLayoutEffect(() => {
    const removal = attachmentRemoval.current;
    return () => removal.dispose();
  }, []);
  useEffect(() => setAttachmentError(null), [composerDraftScope]);
  useLayoutEffect(
    () => () => {
      referenceCheck.current?.abort();
      const operation = attachmentOperation.current;
      if (!operation) return;
      operation.cancelled = true;
      void operation.add.cancel().catch(() => undefined);
    },
    [composerDraftScope, bridgeGeneration, route, settingsOpen, searchOpen],
  );
  const previousBridgeGeneration = useRef(bridgeGeneration);
  useEffect(() => {
    const previous = previousBridgeGeneration.current;
    previousBridgeGeneration.current = bridgeGeneration;
    if (previous === "0" || previous === bridgeGeneration) return;
    taskDrafts.invalidateAttachments();
    newTaskDrafts.invalidateAttachments();
    setAttachmentError(null);
  }, [
    bridgeGeneration,
    newTaskDrafts.invalidateAttachments,
    taskDrafts.invalidateAttachments,
  ]);
  const inboxPage = useInbox(
    client,
    snapshot.inbox,
    inboxOpen,
    bridgeUnavailable,
  );
  const openExternalLink = useCallback(
    async (url: string) => {
      if (viewSyncFailed || !bridgeReady) return false;
      try {
        return (await client.openExternalLink(url)).outcome === "opened";
      } catch {
        return false;
      }
    },
    [bridgeReady, client, viewSyncFailed],
  );
  const markdownWebLink = useMemo(
    () => ({ failedLabel: t("link.open_failed"), onOpen: openExternalLink }),
    [openExternalLink, t],
  );
  useEffect(() => {
    if (typeof document === "undefined" || typeof window === "undefined")
      return;
    return subscribeDocumentAttention(document, window, setDocumentAttention);
  }, []);
  // The completion receipt (features/tasks): the Task shown in the
  // foreground, with nothing over it, has its completion marked seen.
  const suppressedCompletionTaskId = useCompletionReceipt({
    task: newTaskDraftActive ? null : activeTask,
    workbenchRoute: route === "workbench",
    settingsOpen,
    searchOpen,
    modalOpen: taskList.deletion.open,
    taskStageExposed,
    documentAttention,
    bridgeAvailable: !bridgeUnavailable,
  });
  const appMutationDisabled = bridgeUnavailable;
  const taskMutationPending =
    (activeTask !== null && taskOperationPending(`task:${activeTask.id}`)) ||
    approvals.taskMutationPending(activeTask);
  const taskMutationDisabled = appMutationDisabled || taskMutationPending;
  const inputContinuation = pendingInputContinuation(activeTask);
  const taskCanCompose =
    newTaskDraftActive || Boolean(activeTask?.inputAcceptance.available);
  const taskOperationInFlight = Boolean(
    activeTask?.activeOperation ||
    inputContinuation ||
    activeTask?.inputSubmissions.some((input) => input.state === "waiting"),
  );
  const taskDraftAction = {
    task: activeTask,
    allowed: taskCanCompose && !newTaskDraftActive && !bridgeUnavailable,
    prepareRunInput: !taskOperationInFlight,
    audience: attachmentAudience.current,
    workspaces: snapshot.workspaces,
  };
  const taskDraftActionContext = useRef(taskDraftAction);
  taskDraftActionContext.current = taskDraftAction;
  const draftDirectoryId =
    handoff?.pendingWorkspace ??
    (newTaskDrafts.directory.kind === "explicit"
      ? newTaskDrafts.directory.workspaceId
      : appState.draftProjectId);
  const composerWorkspaceId = newTaskDraftActive
    ? draftDirectoryId
    : (activeTask?.workspaceId ?? selectedTaskSummary?.workspaceId);
  const composerWorkspace = snapshot.workspaces.find(
    (workspace) => workspace.id === composerWorkspaceId,
  );
  const composerWorkspaceTitle =
    composerWorkspace?.canonicalRoot || t("workspace.select");
  const newTaskWorkspaceReady = draftDirectoryId
    ? composerWorkspace?.authorization === "available"
    : snapshot.capabilities.automaticWorkspaces;
  const personalComposerCatalog =
    newTaskDraftActive && draftDirectoryId === null;
  const canReadSkills = !bridgeUnavailable && snapshotLoaded && !settingsOpen;
  const composerSkills = useSkillScope(
    "composer",
    snapshot.capabilities.composerSkillVersion,
    canReadSkills &&
      route === "workbench" &&
      (personalComposerCatalog ||
        composerWorkspace?.authorization === "available"),
    composerWorkspace,
  );
  // The Skills page's catalog refresh, held here so that it outlives the
  // page: it still shows running, or its failure, after the person leaves
  // the page and comes back.
  const skillCatalogRefresh = useSkillCatalogRefresh();
  const skillCatalog = composerSkills.catalog;
  const currentComposerDraft = reconcileSkillDraft(composerDraft, skillCatalog);
  useEffect(() => {
    inputHistoryReader.clear();
  }, [
    inputHistoryReader,
    bridgeGeneration,
    snapshot.securityEpoch,
    snapshot.historyEpoch,
    appState.activeTaskId,
    newTaskDraftActive,
  ]);
  useEffect(() => () => inputHistoryReader.clear(), [inputHistoryReader]);
  useEffect(() => {
    if (currentComposerDraft !== composerDraft) {
      composerDraftRef.current = currentComposerDraft;
      updateComposerDraft(currentComposerDraft);
    }
  }, [composerDraft, currentComposerDraft, updateComposerDraft]);
  const skillDraftCurrent =
    draftSkillSelection(composerDraft) === null ||
    isSkillDraftCurrent(composerDraft, skillCatalog);
  const outgoingDraft = handoffInput(
    currentComposerDraft,
    handoff
      ? newTaskDrafts.originalMessage(handoffDraftKey(handoff.operationId))
      : undefined,
  );
  const composerRunInput =
    outgoingDraft && composerDraftToRunInput(outgoingDraft);
  const newTaskModelState = newTaskModelSelectionState(
    snapshot.models,
    handoff?.model ?? newTaskRequestedModel,
  );
  const composerContentReady =
    outgoingDraft !== null &&
    composerDraftHasContent(outgoingDraft) &&
    composerRunInput !== null &&
    composerDraftWithinLimits(composerDraft) &&
    skillDraftCurrent;
  // Unknown results still own their local record, including in other Tasks.
  const localSubmissionCount = localSubmissions.filter(
    (entry) =>
      !entry.reusableDraft &&
      (entry.scope !== composerDraftScope ||
        entry.state === "submitting" ||
        entry.state === "accepted" ||
        entry.state === "unknown"),
  ).length;
  const draftSubmissionSession = submissionSessions.current.get(
    `${bridgeGenerationRef.current}:${composerDraftScope}`,
  );
  const taskIdentityPending =
    newTaskDraftActive &&
    Boolean(draftSubmissionSession && !draftSubmissionSession.creationUnknown);
  useEffect(() => {
    const id = draftSubmissionSession?.targetTaskId;
    if (
      !newTaskDraftActive ||
      !newTaskDraftId ||
      !id ||
      settingsOpen ||
      searchOpen ||
      route !== "workbench" ||
      navigation.taskPending(id)
    )
      return;
    navigation.selectTaskWhenListed(id);
    pendingTaskDraftSource.current = {
      taskId: id,
      draftId: newTaskDraftId,
      generation: bridgeGenerationRef.current,
    };
    void refreshSnapshot();
  }, [
    draftSubmissionSession?.targetTaskId,
    newTaskDraftActive,
    newTaskDraftId,
    settingsOpen,
    searchOpen,
    route,
    refreshSnapshot,
  ]);
  const canCreateTask =
    snapshot.newTaskAdmission.available &&
    newTaskWorkspaceReady &&
    newTaskModelState.valid &&
    !metaskAdmission(
      snapshot.newTaskAdmission,
      newTaskModelState.intent?.targetModelRef,
    );
  const handoffBlocksSubmission =
    newTaskDraftActive &&
    handoffId !== null &&
    !taskIdentityPending &&
    (!handoff || !composerWorkspace || handoffLocked);
  const canSubmit =
    taskCanCompose &&
    !handoffBlocksSubmission &&
    !checkingReferences &&
    composerContentReady &&
    !attachmentBusy &&
    !bridgeUnavailable &&
    !workspaceChoosing &&
    localSubmissionCount < maxLocalTaskSubmissions &&
    (!newTaskDraftActive || taskIdentityPending || canCreateTask);
  const inputDisabledReason: MessageId | undefined =
    localSubmissionCount >= maxLocalTaskSubmissions
      ? "input.local_capacity"
      : undefined;
  const metaskProvider = snapshot.models.providers.find(
    (provider) => provider.id === "metask",
  );
  const taskIntent = activeTask?.modelIntent;
  const taskModelOptions = taskModelCandidates(
    snapshot.models,
    taskIntent?.modelRef ?? null,
  );
  const displayedTaskModelId = taskIntent
    ? modelOptionId(taskIntent.modelRef)
    : "";
  const taskModelOption = taskModelOptions.find(
    (option) => option.selectionId === displayedTaskModelId,
  );
  const composerModelMetadata = newTaskDraftActive
    ? newTaskModelState.selectedMetadata
    : (taskModelOption?.metadata ?? null);
  // The effort choice belongs to the model, so a draft and a Task read the same.
  const composerModelOption = newTaskDraftActive
    ? newTaskModelState.options.find(
        (option) => option.selectionId === newTaskModelState.selectedModelId,
      )
    : taskModelOption;
  const imageDeclaredUnsupported =
    composerDraft.kind === "multimodal" &&
    composerModelMetadata?.capabilities.imageInput === false &&
    composerDraft.attachments.some((attachment) => attachment.kind === "image");
  const attachmentModelWarning = imageDeclaredUnsupported
    ? ("image" as const)
    : null;
  const selectedModelLabel =
    newTaskModelState.selectedModelLabel || t("account.choose_model");
  const modelSetup = useModelSetup({
    snapshot,
    newTaskModel: newTaskModelState,
    requestedModel: newTaskRequestedModel,
    newTaskDraftActive,
    route,
    settingsOpen,
    searchOpen,
    confirmDelete: taskList.deletion.open,
    draft: composerDraft,
    draftHasContent: composerDraftHasContent,
    introduced: hostSettings.settings?.modelSetupIntroduced ?? true,
    recordIntroduction: () =>
      void hostSettings.update({ modelSetupIntroduced: true }).catch(() => {}),
    composer,
  });
  // Readies the new task's draft of a project before it shows: what the
  // handoff, the draft's choices and its submission keep (navigation opens
  // it, app/navigation.ts).
  const prepareNewTaskDraft = useCallback(
    (projectId: string | null) => {
      setHandoffId(null);
      setHandoffNotice(null);
      setNewTaskApprovalOverride(null);
      setNewTaskRequestedModel(null);
      const projectKey = projectId ?? unscopedNewTaskDraftId;
      const instance = newTaskSubmissionInstances.current.get(projectKey) ?? 0;
      const key = `${bridgeGenerationRef.current}:new-task:${projectKey}:${instance}`;
      const session = submissionSessions.current.get(key);
      if (session?.creationUnknown) {
        releaseNewTaskSubmission(key);
      }
      if (
        (!session || session.creationUnknown) &&
        projectId !== null &&
        newTaskDraftId === unscopedNewTaskDraftId &&
        !submissionSessions.current.has(
          `${bridgeGenerationRef.current}:${composerDraftScopeRef.current}`,
        )
      ) {
        if (
          newTaskDrafts.moveDraft(newTaskDraftId, projectKey) ===
          "preserve_both"
        )
          reportDraftPreserved(projectKey);
      }
      if (!session?.targetTaskId) return null;
      pendingTaskDraftSource.current = {
        taskId: session.targetTaskId,
        draftId: projectKey,
        generation: bridgeGenerationRef.current,
      };
      return session.targetTaskId;
    },
    // The draft store's move stays the same for a store.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [newTaskDrafts.moveDraft, newTaskDraftId],
  );
  // Where the person goes, and what that settles (app/navigation.ts).
  const navigation = useNavigation({
    snapshot,
    activeTask,
    activeTaskId: appState.activeTaskId,
    dispatch: dispatchApp,
    composer,
    modelSetup,
    renaming: taskList.rename.editor !== null,
    newTaskProjectId: initialNewTaskProjectId,
    leaveHandoff: () => {
      setHandoffId(null);
      setHandoffNotice(null);
    },
    prepareNewTaskDraft,
    // Search's own, below; called only once this render is done.
    search: {
      opening: () => search.opening(),
      closed: () => search.closed(),
    },
    searchButton,
    taskStage,
  });
  // What global search shows (features/search).
  const search = useGlobalSearch({
    open: searchOpen,
    snapshot,
    generation: bridgeGeneration,
    route,
    activeTaskId: appState.activeTaskId,
    openTask: navigation.openTask,
    showResult: navigation.showSearchResult,
  });
  const [quickModelOwner, setQuickModelOwner] = useState<string | null>(null);
  const modelContext =
    route === "workbench" &&
    !settingsOpen &&
    !searchOpen &&
    !viewSyncFailed &&
    !connectionBusy
      ? JSON.stringify([bridgeGeneration, composerDraftScope])
      : null;
  const modelOwner =
    !bridgeUnavailable &&
    modelSetup.customProvidersAvailable &&
    snapshot.models.persistenceHealth === "ready"
      ? modelContext
      : null;
  // Admitting a new key briefly revokes the snapshot. Keep only the original
  // conversation's dialog controller mounted while it verifies the new view.
  const showQuickModel =
    quickModelOwner !== null &&
    quickModelOwner === modelContext &&
    (modelOwner !== null || !snapshotLoaded || !bridgeReady);
  useEffect(() => {
    if (!showQuickModel) setQuickModelOwner(null);
  }, [showQuickModel]);
  function manageModels() {
    setQuickModelOwner(null);
    navigation.openSettings("models", composerModelTrigger.current);
  }
  function runModelSetupAction(action: ModelSetupAction) {
    switch (action) {
      case "start":
        modelSetup.openSetup();
        break;
      case "login":
        modelSetup.finish();
        account.beginLogin();
        break;
      case "cancel":
        account.cancel();
        break;
      case "confirm":
        account.retryRefresh();
        break;
      case "refresh":
        modelConfiguration.refreshCatalog();
        break;
      case "choose_model":
        composerModelTrigger.current?.focus();
        composerModelTrigger.current?.click();
        break;
      case "models":
        navigation.openSettings("models");
        break;
      case "schedules":
        navigation.showPage("scheduled-tasks");
        break;
    }
  }
  const taskModelLabel = taskIntent
    ? modelDisplayLabel(snapshot.models, taskIntent.modelRef)
    : activeTask
      ? activeTask.binding.model
      : selectedModelLabel;
  const taskModelPolicy = taskModelSelectionPolicy(activeTask);
  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  async function refreshCommittedView() {
    await refreshSnapshot().catch(() => undefined);
  }
  // Subscribe before connection bootstrap, including a queued native click.
  useEffect(() => {
    if (!client.available()) return;
    return client.onTaskOpen(
      navigation.taskOpenRequested,
      navigation.notificationUnavailable,
    );
  }, [client, navigation.taskOpenRequested]);
  // System notifications are written here and shown by the Host, which does
  // not know the language. Register before connection bootstrap, so the first
  // notification of the session is already in the user's language, and again
  // on every change: `t` is a new function for each locale. A refused
  // registration leaves the Host with no table, and it then sends the title
  // and the task name alone rather than an English body.
  useEffect(() => {
    if (!client.available()) return;
    client
      .registerNotificationText({ ...notificationTextRegistration(t), locale })
      .catch(() => undefined);
  }, [client, locale, t]);
  // The snapshot acceptance hub. HostProvider owns the connection; the steps
  // below write state of several features, in this order, before rendering.
  useEffect(() => {
    const removeHub = hostConnection.listen({
      onSnapshot: (next, generation) => {
        const previous = snapshotStore.get();
        if (previous && previous.securityEpoch !== next.securityEpoch)
          setHistoryRequests((goals) =>
            narrowHistoryGoals(goals, taskReadingMemory.reading),
          );
        if (
          previous &&
          (previous.securityEpoch !== next.securityEpoch ||
            previous.historyEpoch !== next.historyEpoch)
        )
          inputHistoryReader.clear();
        // Accepting runs the store's listeners at once, in the order they
        // subscribed: the account's feedback (features/account/hooks.ts),
        // then the approvals' answers and requests
        // (features/approvals/hooks.ts). They observe the snapshot here,
        // before the steps below.
        snapshotWriter.accept(next);
        setLocalSubmissions((entries) =>
          entries.flatMap((entry) => {
            if (
              taskHasSubmission(
                next.tasks.find((task) => task.id === entry.taskId),
                entry.operationId,
              )
            )
              return [];
            const observed = next.receipts.some(
              (receipt) =>
                receipt.taskId === entry.taskId &&
                receipt.operationId === entry.operationId &&
                receipt.observed,
            );
            return [
              {
                ...entry,
                state:
                  observed &&
                  (entry.state === "unknown" || entry.state === "submitting")
                    ? ("accepted" as const)
                    : entry.state,
              },
            ];
          }),
        );
        reconcileSubmissionProjection(next, generation);
        const projectedTaskIds = next.taskIndex.map((task) => task.id);
        setHistoryRequests((goals) => {
          if (Object.keys(goals).every((id) => projectedTaskIds.includes(id)))
            return goals;
          return Object.fromEntries(
            Object.entries(goals).filter(([id]) =>
              projectedTaskIds.includes(id),
            ),
          );
        });
        const discardedAttachments = taskDrafts.pruneDrafts([
          ...projectedTaskIds,
          ...pendingTaskDraftRetention.current,
        ]);
        for (const attachment of discardedAttachments)
          void client
            .releaseAttachment(attachment.token)
            .catch(() => undefined);
        for (const taskId of projectedTaskIds)
          pendingTaskDraftRetention.current.delete(taskId);
        for (const [key, session] of submissionSessions.current) {
          const taskId = session.targetTaskId;
          if (
            taskId &&
            !selectableTask(next, taskId) &&
            !pendingTaskDraftRetention.current.has(taskId)
          )
            releaseNewTaskSubmission(key);
        }
        dispatchApp({
          type: "snapshot.accepted",
          snapshot: next,
          receivedAt: performance.now(),
          generation,
        });
        // The Task waiting to open opens if this snapshot lists it, after
        // the reducer took the snapshot; the draft kept for it moves first.
        navigation.openListedTask(next, (taskId) => {
          const source = pendingTaskDraftSource.current;
          if (source?.taskId !== taskId) return;
          const draft = newTaskDrafts.currentDraft(source.draftId);
          if (draft && source.generation === bridgeGenerationRef.current) {
            taskDrafts.setDraft(taskId, draft);
            newTaskDrafts.clearDraft(source.draftId);
          }
          pendingTaskDraftSource.current = null;
        });
      },
      onStatus: (next) => {
        if (next.kind === "connected") setRootRenderBlockReason(null);
        else if (
          next.kind !== "recovering" &&
          next.failure === "bootstrap_failed"
        )
          setRootRenderBlockReason("bootstrap_failed");
        const status = connectionStatus(next);
        updateFeedbackState((current) =>
          observeFeedback(
            current,
            "connection",
            "condition",
            next.kind === "connected" ? null : status,
          ),
        );
      },
      onSecurityInvalidated: (securityEpoch, generation) => {
        inputHistoryReader.clear();
        invalidateFeedbackSecurity();
        snapshotWriter.clear();
        // Where each Task was read holds no Host content: keep it, and ask
        // again only for the history it needs.
        setHistoryRequests((goals) =>
          narrowHistoryGoals(goals, taskReadingMemory.reading),
        );
        taskPanel.securityInvalidated();
        dispatchApp({
          type: "security.invalidated",
          securityEpoch,
          generation,
        });
      },
      onGeneration: (generation) => {
        inputHistoryReader.clear();
        resetFeedbackContext();
        setHistoryRequests({});
        taskReadingMemory.reading.clear();
        taskReadingMemory.processDisclosure.clear();
        taskReadingMemory.toolDisclosure.clear();
        approvals.startGeneration(generation);
        snapshotWriter.clear();
        if (attachmentOperation.current) {
          attachmentOperation.current.cancelled = true;
          void attachmentOperation.current.add.cancel().catch(() => undefined);
        }
        dispatchApp({ type: "generation.started", generation });
      },
    });
    return () => {
      removeHub();
      setRootRenderBlockReason(null);
    };
  }, [hostConnection, approvals.startGeneration, taskDrafts.pruneDrafts]);
  useEffect(() => {
    const management =
      route === "skills"
        ? "skills"
        : route === "mcp"
          ? "mcp"
          : route === "scheduled-tasks"
            ? "schedules"
            : "none";
    void hostConnection
      .setScope({
        taskId: route === "workbench" ? appState.activeTaskId : null,
        beforeRunId: route === "workbench" ? historyCursor : null,
        runLimit: 4,
        management,
        search: searchOpen,
        searchQuery: searchOpen ? search.hostQuery : "",
        searchCursor: searchOpen ? search.cursor : null,
        receipts: localSubmissions.flatMap((entry) =>
          entry.taskId &&
          (entry.state === "submitting" ||
            entry.state === "accepted" ||
            entry.state === "unknown")
            ? [{ taskId: entry.taskId, operationId: entry.operationId }]
            : [],
        ),
      })
      .catch(() => undefined);
  }, [
    hostConnection,
    route,
    appState.activeTaskId,
    bridgeGeneration,
    searchOpen,
    localSubmissions,
    historyCursor,
    search.hostQuery,
    search.cursor,
  ]);
  // A record that turns unknown owns its own reconciliation: the snapshot that
  // reveals it may already have been read, and an idle Host publishes no other.
  useEffect(() => {
    const snapshot = snapshotStore.get();
    if (snapshot) reconcileSubmissionProjection(snapshot, bridgeGeneration);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [localSubmissions, bridgeGeneration]);
  useEffect(() => {
    if (!appState.activeTaskId || appState.draftOpen) return;
    for (const [key, session] of submissionSessions.current) {
      if (
        !key.includes(":new-task:") ||
        session.targetTaskId !== appState.activeTaskId
      )
        continue;
      releaseNewTaskSubmission(key);
    }
  }, [appState.activeTaskId, appState.draftOpen]);
  // The native shortcut that opens Settings (app/navigation.ts).
  useEffect(() => {
    if (!client.available()) return;
    return client.onShortcut((detail) => {
      if (detail.id !== "settings.open") return;
      navigation.settingsShortcut();
    });
  }, [client, navigation.settingsShortcut]);
  useEffect(() => {
    if (
      !snapshot.newTaskAdmission.available ||
      appState.activeTaskId !== null ||
      appState.draftOpen
    )
      return;
    dispatchApp({
      type: "task.draft.opened",
      projectId: null,
    });
    window.requestAnimationFrame(() => composer.current?.focus());
  }, [
    appState.activeTaskId,
    snapshot.newTaskAdmission.available,
    appState.draftOpen,
  ]);
  function focusPendingFromTaskPanel() {
    const panel = document.getElementById("task-panel");
    if (panel && window.getComputedStyle(panel).position === "fixed")
      taskPanel.dismiss(false);
    window.requestAnimationFrame(navigation.focusPendingRequest);
  }
  function setCancelPendingForTask(taskId: string, pending: boolean) {
    if (pending) cancelPendingTasks.current.add(taskId);
    else cancelPendingTasks.current.delete(taskId);
    setCancelPending((current) => {
      const next = { ...current };
      if (pending) next[taskId] = true;
      else delete next[taskId];
      return next;
    });
  }
  async function selectModelForTask(selectionId: string) {
    const task = activeTask;
    const option = taskModelOptions.find(
      (option) => option.selectionId === selectionId,
    );
    if (!task || !option || bridgeUnavailable) return;
    // Held under the Task's key; what the choice does after its answer is
    // as it was, until the Composer's model props move (PR 15).
    await taskOperation.run(() => sendTaskModelChoice(task, option), {
      key: `task:${task.id}`,
    });
  }
  async function sendTaskModelChoice(
    task: NonNullable<typeof activeTask>,
    option: (typeof taskModelOptions)[number],
  ) {
    const feedbackToken = beginOperationFeedback(`task-model:${task.id}`, {
      scope: "task",
      taskId: task.id,
    });
    try {
      const result = await client.selectTaskModel(
        task.id,
        task.modelIntent?.selectionRevision ?? "0",
        option.modelRef,
        option.sourceGeneration,
        option.catalogGeneration,
      );
      if (!result.accepted) {
        await refreshSnapshot().catch(() => undefined);
        settleOperationFeedback(
          feedbackToken,
          attentionStatus(mutationReasonMessageId(result.reason), {
            scope: "task",
            taskId: task.id,
          }),
        );
        return;
      }
      settleOperationFeedback(feedbackToken, null);
      await refreshCommittedView();
    } catch (error) {
      await refreshSnapshot().catch(() => undefined);
      settleOperationFeedback(
        feedbackToken,
        attentionStatus(
          "feedback.unconfirmed",
          {
            scope: "task",
            taskId: task.id,
          },
          {
            diagnostic: errorText(error),
            values: { operation: t("operation.execution") },
          },
        ),
        snapshot.securityEpoch,
      );
    }
  }
  function beginDraftContextChange() {
    const session = submissionSessions.current.get(
      `${bridgeGenerationRef.current}:${composerDraftScopeRef.current}`,
    );
    return (
      !appMutationDisabled &&
      !handoffLocked &&
      !(session && !session.creationUnknown) &&
      !workspaceChoosing
    );
  }
  function reportDraftPreserved(targetId: string) {
    const targetScope = `new-task:${targetId}:${newTaskSubmissionInstances.current.get(targetId) ?? 0}`;
    const audience = { scope: "workspace" as const, workspaceId: null };
    const token = beginOperationFeedback(
      `workspace:selection:${targetScope}`,
      audience,
    );
    settleOperationFeedback(
      token,
      attentionStatus("task.draft_preserved", audience),
    );
  }
  function retireUnknownDraftSubmission() {
    const key = `${bridgeGenerationRef.current}:${composerDraftScope}`;
    const session = submissionSessions.current.get(key);
    if (session?.creationUnknown && newTaskDraftId) {
      releaseNewTaskSubmission(key);
    }
  }
  async function chooseWorkspaceForDraft() {
    if (!beginDraftContextChange()) return null;
    const requestedAudience = attachmentAudience.current;
    const current = () => attachmentAudience.current === requestedAudience;
    const result = await workspaceChoices.choose({
      source: `workspace:selection:${composerDraftScope}`,
      audience: {
        scope: "workspace",
        workspaceId: composerWorkspaceId ?? null,
      },
      // A failure shows only while the draft that asked is still in view.
      settle: (outcome) => {
        if (outcome.kind === "settled" || !current()) return null;
        const diagnostic = errorText(outcome.error);
        return attentionStatus(
          diagnostic === "WorkspaceDirectoryCapacity"
            ? "workspace.directory_capacity"
            : "workspace.selection_failed",
          { scope: "workspace", workspaceId: null },
          { diagnostic },
        );
      },
    });
    if (!result?.selected || !current()) return null;
    retireUnknownDraftSubmission();
    newTaskDrafts.setDirectory({
      kind: "explicit",
      workspaceId: result.workspaceId,
    });
    return result;
  }
  function setDraftWorkspaceById(workspaceId: string) {
    if (!beginDraftContextChange()) return;
    if (
      workspaceId !== automaticWorkspaceOptionId &&
      !projects.some(
        (workspace) =>
          workspace.id === workspaceId &&
          workspace.authorization === "available",
      )
    )
      return;
    retireUnknownDraftSubmission();
    newTaskDrafts.setDirectory({
      kind: "explicit",
      workspaceId:
        workspaceId === automaticWorkspaceOptionId ? null : workspaceId,
    });
    window.requestAnimationFrame(() => composer.current?.focus());
  }
  function rememberHandoff(draft: HandoffDraft) {
    draftStore.set(
      { kind: "handoff", operationId: draft.operationId },
      handoffRecord(draft),
    );
  }
  const verifyDraftAliases = useCallback(
    (source: HandoffSource, storeId: string, title: string) => {
      try {
        const saved = draftStore
          .handoffRecords()
          .map(({ operationId, record }) =>
            restoredHandoffDraft(
              operationId,
              draftStore.storeIdentity ?? "",
              record,
            ),
          );
        for (const draft of matchingDrafts(
          saved,
          source.account,
          storeId,
          source.referenced,
          source.canonical,
        )) {
          if (draft.pendingWorkspace) continue;
          const aliases = [
            ...new Set([...draft.aliases, source.referenced, source.canonical]),
          ];
          if (
            aliases.length === draft.aliases.length &&
            draft.source.canonical === source.canonical &&
            draft.title === title
          )
            continue;
          rememberHandoff({
            ...draft,
            title,
            aliases,
            source: { ...draft.source, canonical: source.canonical },
          });
        }
      } catch {
        setHandoffNotice("handoff.store_failed");
      }
    },
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [draftStore],
  );
  function showHandoffDraft(draft: HandoffDraft) {
    navigation.forgetPendingTask();
    pendingTaskDraftSource.current = null;
    inboxPage.closeTask();
    setHandoffNotice(null);
    setHandoffId(draft.operationId);
    setNewTaskApprovalOverride(null);
    setNewTaskRequestedModel(draft.model);
    dispatchApp({ type: "task.draft.opened", projectId: null });
    navigation.showPage("workbench");
  }
  function startHandoffDraft(
    source: HandoffSource,
    storeId: string,
    task: InboxTaskView,
    message?: InboxMessage,
  ) {
    const { draft, originalMessage } = newHandoffDraft(
      newComposerOperationId(),
      source,
      storeId,
      task.name,
      message,
    );
    try {
      const initial = {
        kind: "text" as const,
        text: t("handoff.task_prompt", { id: source.canonical }),
      };
      if (!composerDraftWithinLimits(initial)) {
        setHandoffNotice("handoff.prompt_too_long");
        return;
      }
      rememberHandoff(draft);
      newTaskDrafts.startDraft(
        handoffDraftKey(draft.operationId),
        initial,
        originalMessage,
      );
      showHandoffDraft(draft);
    } catch {
      setHandoffNotice("handoff.store_failed");
    }
  }
  function openLinkedSession(id: string) {
    inboxPage.closeTask();
    navigation.openTask(id);
  }
  async function finishDraftCreation(
    draft: HandoffDraft,
    id: string,
    recovered: boolean,
  ) {
    const key = handoffDraftKey(draft.operationId);
    // A recovery transfers the unsent input only to an empty composer, so
    // the Task's own draft is read before it is compared.
    if (recovered) await taskDrafts.loadDraft(id);
    const recoveredInput = recovered
      ? handoffInput(
          newTaskDrafts.getDraft(key),
          newTaskDrafts.originalMessage(key),
        )
      : null;
    // If both drafts have edits, leave the source available for explicit use.
    const keepSource =
      recovered &&
      (!recoveredInput || composerDraftHasContent(taskDrafts.getDraft(id)));
    if (!keepSource) {
      // The Task's draft first, then the handoff's slot and its record.
      if (recoveredInput) taskDrafts.setDraft(id, recoveredInput);
      newTaskDrafts.discardDraft(key);
      draftStore.set({ kind: "handoff", operationId: draft.operationId }, null);
    }
    setHandoffId(null);
    setHandoffNotice(
      recovered && !recoveredInput
        ? "handoff.quote_failed"
        : keepSource
          ? "handoff.both_drafts"
          : recovered
            ? "handoff.recovered"
            : null,
    );
    pendingTaskDraftRetention.current.add(id);
    pendingTaskDraftSource.current = null;
    navigation.selectTaskWhenListed(id);
    navigation.showPage("workbench");
    void refreshSnapshot();
  }
  async function reconcileDraft() {
    if (!handoff || !handoff.pendingWorkspace || handoffRequest.current) return;
    const draft = handoff;
    const generation = bridgeGenerationRef.current;
    const scope = composerDraftScope;
    const binding = snapshot.inbox.binding;
    handoffRequest.current = draft.operationId;
    setHandoffBusy(true);
    try {
      const id = await client.reconcileHandoff({
        operationId: draft.operationId,
        storeId: draft.storeId,
        source: { ...draft.source, binding },
      });
      if (
        generation !== bridgeGenerationRef.current ||
        snapshotStore.get()?.inbox.accountScope !== draft.source.account ||
        composerDraftScopeRef.current !== scope ||
        attachmentAudience.current.route !== "workbench"
      )
        return;
      if (id) await finishDraftCreation(draft, id, true);
      else {
        rememberHandoff({ ...draft, pendingWorkspace: null });
        setHandoffNotice("handoff.not_created");
      }
    } catch {
      setHandoffNotice("handoff.pending");
    } finally {
      handoffRequest.current = null;
      setHandoffBusy(false);
    }
  }
  async function submitRun() {
    if (
      !canSubmit ||
      attachmentBusyRef.current ||
      attachmentRemoval.current.busy
    )
      return;
    const drafted = composerDraftRef.current;
    const submitted = handoffInput(
      reconcileSkillDraft(drafted, skillCatalog),
      handoff
        ? newTaskDrafts.originalMessage(handoffDraftKey(handoff.operationId))
        : undefined,
    );
    if (!submitted) return;
    const input = composerDraftToRunInput(submitted);
    if (!input || referenceCheck.current) return;
    if (submitted.kind === "multimodal") {
      const targets = submitted.attachments.flatMap((a) =>
        a.reference?.target ? [a.reference.target] : [],
      );
      if (targets.length) {
        const controller = new AbortController();
        const audience = attachmentAudience.current;
        const current = () =>
          !controller.signal.aborted &&
          audience === attachmentAudience.current &&
          taskDraftActionContext.current.allowed &&
          composerDraftRef.current === drafted &&
          !attachmentBusyRef.current &&
          !attachmentRemoval.current.busy;
        referenceCheck.current = controller;
        setCheckingReferences(true);
        try {
          for (const target of targets) {
            const result = await runFileAction(
              target,
              "check_current",
              controller.signal,
            );
            if (!current()) return;
            if (result !== "ready") {
              setAttachmentError(
                result === "changed" ? "file_changed" : "reference_unavailable",
              );
              return;
            }
          }
        } catch {
          if (current()) setAttachmentError("reference_unavailable");
          return;
        } finally {
          referenceCheck.current = null;
          setCheckingReferences(false);
        }
      }
    }
    const scope = composerDraftScope;
    const generation = bridgeGenerationRef.current;
    const operationId = newComposerOperationId();
    const draftId = newTaskDraftId;
    let taskId = !newTaskDraftActive ? (activeTask?.id ?? null) : null;
    if (handoff) {
      if (
        !composerWorkspace ||
        !newTaskModelState.intent ||
        handoff.pendingWorkspace ||
        handoffRequest.current
      )
        return;
      handoffRequest.current = handoff.operationId;
      setHandoffBusy(true);
      let issued = false;
      const binding = snapshot.inbox.binding;
      const current = () =>
        bridgeGenerationRef.current === generation &&
        composerDraftScopeRef.current === scope &&
        snapshotStore.get()?.inbox.binding === binding &&
        snapshotStore.get()?.inbox.accountScope === handoff.source.account &&
        attachmentAudience.current.route === "workbench";
      try {
        const detail = await client.readInboxTask(
          binding,
          handoff.source.referenced,
        );
        if (!current()) return;
        if (
          detail.state !== "ready" ||
          !detail.task?.canLink ||
          detail.task.id !== handoff.source.canonical
        ) {
          setHandoffNotice("handoff.stale");
          return;
        }
        const source = {
          ...handoff.source,
          binding,
          canonical: detail.task.id,
        };
        const pending = {
          ...handoff,
          source,
          aliases: [...new Set([...handoff.aliases, source.canonical])],
          model: newTaskModelState.intent.targetModelRef,
          pendingWorkspace: composerWorkspace.id,
        };
        // The pending mark is on disk before the creation goes out, so a
        // restart reconciles it instead of creating the Task twice.
        if (
          !(await draftStore.persist(
            { kind: "handoff", operationId: pending.operationId },
            handoffRecord(pending),
          ))
        ) {
          if (current()) setHandoffNotice("handoff.store_failed");
          return;
        }
        issued = true;
        const created = await client.createTask(
          {
            kind: "manual",
            workspaceId: composerWorkspace.id,
            expectedWorkspaceEpoch: composerWorkspace.epoch,
          },
          newTaskModelState.intent,
          runInputSkill(input)?.catalogRevision ?? null,
          runInputSkill(input)?.selectionRevision ?? null,
          newTaskApprovalMode,
          composerWorkspace.projectEntry ? composerWorkspace.id : null,
          {
            source,
            storeId: pending.storeId,
            operationId: pending.operationId,
          },
        );
        if (!created.accepted) {
          rememberHandoff({ ...pending, pendingWorkspace: null });
          if (current())
            setHandoffNotice(mutationReasonMessageId(created.reason));
          return;
        }
        if (!current()) return;
        taskId = created.taskId;
        await finishDraftCreation(pending, taskId, Boolean(created.existing));
        if (created.existing) return;
      } catch {
        if (current())
          setHandoffNotice(issued ? "handoff.pending" : "handoff.unavailable");
        return;
      } finally {
        handoffRequest.current = null;
        setHandoffBusy(false);
      }
    }
    const key = `${generation}:${scope}`;
    const audience = attachmentAudience.current;
    let session = submissionSessions.current.get(key);
    if (!session) {
      if (!taskId && !newTaskModelState.intent) return;
      session = new TaskSubmissionSession({
        taskId,
        current: () => bridgeGenerationRef.current === generation,
        send: (id, target, value) => client.sendInput(id, target, value),
        stop: (target) => client.stopTask(target),
        create: () =>
          client.createTask(
            composerWorkspace
              ? {
                  kind: "manual",
                  workspaceId: composerWorkspace.id,
                  expectedWorkspaceEpoch: composerWorkspace.epoch,
                  ensureProjectEntry: true,
                }
              : { kind: "automatic" },
            newTaskModelState.intent!,
            runInputSkill(input)?.catalogRevision ?? null,
            runInputSkill(input)?.selectionRevision ?? null,
            newTaskApprovalMode,
            null,
          ),
        onCreated: (id) => {
          pendingTaskDraftRetention.current.add(id);
          if (
            composerDraftScopeRef.current !== scope ||
            attachmentAudience.current.route !== audience.route ||
            attachmentAudience.current.settingsOpen !== audience.settingsOpen ||
            attachmentAudience.current.searchOpen !== audience.searchOpen ||
            submissionSessions.current.get(key) !== session
          )
            return;
          setNewTaskApprovalOverride(null);
          setNewTaskRequestedModel(null);
          navigation.selectTaskWhenListed(id);
          if (draftId)
            pendingTaskDraftSource.current = {
              taskId: id,
              draftId,
              generation,
            };
        },
      });
      submissionSessions.current.set(key, session);
    }
    // The submission owns this draft now. Responses never clear a later
    // draft. The Host keeps the text until the submission is accepted.
    if (draftId) newTaskDrafts.holdSubmitted(draftId);
    else if (taskId) taskDrafts.holdSubmitted(taskId);
    composerDraftRef.current = emptyComposerDraft();
    const anchor = localReadingAnchor(
      snapshotStore.get()?.tasks.find((task) => task.id === taskId) ?? null,
      ++localSubmissionSequence.current,
    );
    const retained = localSubmissionsRef.current.filter(
      (entry) => entry.reusableDraft,
    );
    const retired = retained.slice(
      0,
      Math.max(0, retained.length - maxLocalTaskSubmissions + 1),
    );
    const retiredIds = new Set(retired.map((entry) => entry.operationId));
    setLocalSubmissions((entries) => [
      ...entries.filter(
        (entry) =>
          !retiredIds.has(entry.operationId) &&
          (entry.scope !== scope ||
            entry.reusableDraft ||
            entry.state === "submitting" ||
            entry.state === "accepted" ||
            entry.state === "unknown"),
      ),
      {
        operationId,
        taskId,
        scope,
        generation,
        draft: submitted,
        anchor,
        state: "submitting",
      },
    ]);
    void releaseRejectedDraftAttachments(retired, generation);
    const result = await session.submit(
      operationId,
      input,
      (target) => {
        setLocalSubmissions((entries) =>
          entries.map((entry) =>
            entry.operationId === operationId
              ? { ...entry, taskId: target }
              : entry,
          ),
        );
      },
      () => {
        setLocalSubmissions((entries) =>
          entries.map((entry) =>
            entry.operationId === operationId
              ? { ...entry, state: "cancelled" }
              : entry,
          ),
        );
      },
    );
    if (draftId)
      newTaskDrafts.releaseSubmitted(draftId, result.kind === "accepted");
    else if (taskId)
      taskDrafts.releaseSubmitted(taskId, result.kind === "accepted");
    if (bridgeGenerationRef.current !== generation) return;
    const reusableDraft =
      result.kind === "create_rejected" || result.kind === "rejected";
    if (
      result.kind === "create_rejected" &&
      session.canReleaseAfterCreationRejection &&
      submissionSessions.current.get(key) === session
    )
      submissionSessions.current.delete(key);
    const state =
      result.kind === "accepted"
        ? "accepted"
        : result.kind === "cancelled"
          ? "cancelled"
          : result.kind === "unknown"
            ? "unknown"
            : "failed";
    setLocalSubmissions((entries) =>
      entries.map((entry) =>
        entry.operationId === operationId
          ? {
              ...entry,
              state,
              reusableDraft,
              inputSize:
                result.kind === "rejected" ? result.inputSize : undefined,
              reason: "reason" in result ? result.reason : undefined,
              blockingTaskId:
                "blockingTaskId" in result ? result.blockingTaskId : undefined,
            }
          : entry,
      ),
    );
    await refreshSnapshot().catch(() => undefined);
  }

  async function actOnFailedInput(
    taskId: string,
    original: string,
    discard: boolean,
  ) {
    const key = `${taskId}:${original}`;
    if (bridgeUnavailable || inputRetryActions.current.has(key)) return;
    inputRetryActions.current.add(key);
    const audience = { scope: "task" as const, taskId };
    const feedback = beginOperationFeedback(`input-retry:${key}`, audience);
    const operationId = newComposerOperationId();
    try {
      if (discard) {
        await client.discardInputRetry(taskId, original);
        settleOperationFeedback(feedback, null);
      } else {
        const result = await client.retryInput(taskId, original, operationId);
        settleOperationFeedback(
          feedback,
          result.outcome === "accepted"
            ? null
            : attentionStatus(mutationReasonMessageId(result.reason), audience),
        );
      }
    } catch {
      const observed = discard
        ? false
        : await client
            .fetchSnapshot({
              taskId,
              beforeRunId: null,
              runLimit: 1,
              management: "none",
              search: false,
              searchQuery: "",
              searchCursor: null,
              receipts: [{ taskId, operationId }],
            })
            .then(
              (snapshot) =>
                snapshot.receipts.some(
                  (receipt) =>
                    receipt.taskId === taskId &&
                    receipt.operationId === operationId &&
                    receipt.observed,
                ),
              () => false,
            );
      settleOperationFeedback(
        feedback,
        observed ? null : attentionStatus("feedback.unconfirmed", audience),
      );
    } finally {
      inputRetryActions.current.delete(key);
      await refreshSnapshot().catch(() => undefined);
    }
  }
  /**
   * Replaces one earlier message and reruns the conversation from it. The
   * text is that run's own recorded input as the user edited it; Product
   * knows which conversation position it belongs to, so nothing is sent from
   * here but the run it replaces.
   */
  // The messages the user had queued behind the turns an edit replaces never
  // ran, and the Host drops them along with those turns. Their text comes back
  // to the composer instead of disappearing: it is read before the command and
  // applied only once the edit is accepted, so a rejected edit leaves the
  // queue and the draft exactly as they were.
  function queuedDraftText(taskId: string): readonly string[] {
    const task = snapshot.tasks.find((candidate) => candidate.id === taskId);
    return (task?.inputSubmissions ?? [])
      .filter((record) => record.state === "waiting")
      .map((record) =>
        record.input.kind === "text" && !record.input.redacted
          ? record.input.text
          : "",
      )
      .filter((part) => part.trim().length !== 0);
  }

  function restoreQueuedDraftText(taskId: string, queued: readonly string[]) {
    if (queued.length === 0) return;
    const draft = taskDrafts.getDraft(taskId);
    // An attachment or Skill draft is the user's own composition, so recovered
    // text never replaces it.
    if (draft.kind !== "text") return;
    const parts = [...queued, draft.text].filter(
      (part) => part.trim().length !== 0,
    );
    // The composer holds a bounded draft, so the oldest recovered messages
    // give way to the newest instead of the draft refusing to hold anything.
    for (let start = 0; start < parts.length; start++) {
      const candidate: ComposerDraft = {
        kind: "text",
        text: parts.slice(start).join("\n\n"),
      };
      if (!composerDraftWithinLimits(candidate)) continue;
      if (candidate.text !== draft.text) taskDrafts.setDraft(taskId, candidate);
      return;
    }
  }

  async function editRunInput(taskId: string, runId: string, text: string) {
    const key = `input-edit:${taskId}:${runId}`;
    if (bridgeUnavailable || inputRetryActions.current.has(key)) return false;
    inputRetryActions.current.add(key);
    const audience = { scope: "task" as const, taskId };
    const feedback = beginOperationFeedback(key, audience);
    const operationId = newComposerOperationId();
    const queued = queuedDraftText(taskId);
    try {
      const result = await client.editInput(operationId, taskId, runId, {
        kind: "text",
        text,
      });
      if (result.outcome === "accepted") restoreQueuedDraftText(taskId, queued);
      settleOperationFeedback(
        feedback,
        result.outcome === "accepted"
          ? null
          : attentionStatus(mutationReasonMessageId(result.reason), audience),
      );
      return result.outcome === "accepted";
    } catch {
      settleOperationFeedback(
        feedback,
        attentionStatus("feedback.unconfirmed", audience),
      );
      return false;
    } finally {
      inputRetryActions.current.delete(key);
      await refreshSnapshot().catch(() => undefined);
    }
  }
  async function retryFailedSessionClose(taskId: string, bindingEpoch: string) {
    const key = `session-close:${taskId}`;
    if (bridgeUnavailable || inputRetryActions.current.has(key)) return;
    inputRetryActions.current.add(key);
    const audience = { scope: "task" as const, taskId };
    const feedback = beginOperationFeedback(key, audience);
    try {
      const accepted = await client.retrySessionClose(taskId, bindingEpoch);
      settleOperationFeedback(
        feedback,
        accepted
          ? null
          : attentionStatus("input.session_close_failed", audience),
      );
    } catch {
      settleOperationFeedback(
        feedback,
        attentionStatus("feedback.unconfirmed", audience),
      );
    } finally {
      await refreshSnapshot().catch(() => undefined);
      inputRetryActions.current.delete(key);
    }
  }

  async function releaseRejectedDraftAttachments(
    entries: readonly LocalTaskSubmission[],
    generation: string,
  ) {
    const attachments = entries.flatMap((entry) =>
      entry.generation === generation && entry.draft.kind === "multimodal"
        ? entry.draft.attachments
        : [],
    );
    await Promise.all(
      attachments.map((attachment) =>
        client.releaseAttachment(attachment.token).catch(() => undefined),
      ),
    );
  }

  async function addAttachments(
    source: AddSource = { kind: "picker" },
    reference?: { file: ConversationFile; detail: string },
    signal?: AbortSignal,
  ) {
    if (signal?.aborted) return;
    const requestedAudience = attachmentAudience.current;
    if (attachmentBusyRef.current || attachmentRemoval.current.busy) {
      setAttachmentError("input_busy");
      return;
    }
    if (
      bridgeUnavailable ||
      !snapshot.capabilities.attachments.enabled ||
      !taskCanCompose
    ) {
      setAttachmentError("input_unavailable");
      return;
    }
    const requestedScope = composerDraftScopeRef.current;
    const requestedGeneration = bridgeGenerationRef.current;
    const target = newTaskDraftActive ? newTaskDrafts : taskDrafts;
    const targetId = newTaskDraftActive
      ? newTaskDraftId
      : (activeTask?.id ?? null);
    const requestedDraft = target.currentDraft(targetId);
    if (!requestedDraft) return;
    if (
      reference &&
      requestedDraft.kind === "multimodal" &&
      requestedDraft.attachments.some(
        (item) => item.reference?.key === reference.file.key,
      )
    )
      return true;
    const maxFiles = snapshot.capabilities.attachments.maxFiles;
    const remainingFiles = remainingAttachmentFiles(requestedDraft, maxFiles);
    const selectedCount =
      source.kind === "file_bytes"
        ? source.files.length
        : source.kind === "native_paths"
          ? source.paths.length
          : null;
    if (
      remainingFiles === 0 ||
      (selectedCount !== null && selectedCount > remainingFiles)
    ) {
      setAttachmentError("too_many_files");
      return;
    }
    let add: AttachmentAddOperation;
    try {
      add = client.createAttachmentAdd(async () => {
        if (requestedGeneration !== bridgeGenerationRef.current) return;
        taskDrafts.invalidateAttachments();
        newTaskDrafts.invalidateAttachments();
        await retryViewSynchronization({
          replaceConnection: true,
          expectedGeneration: requestedGeneration,
        });
      }, remainingFiles);
    } catch (error) {
      setAttachmentError(errorText(error));
      return;
    }
    const pendingFiles =
      source.kind === "file_bytes"
        ? source.files.map(({ name, size }) => ({ name, size }))
        : source.kind === "native_paths"
          ? source.paths.map((path) => ({
              name: path.split(/[\\/]/).pop() ?? "",
            }))
          : [];
    const operation = {
      cancelled: false,
      add,
      scope: requestedScope,
      pendingFiles,
    };
    const abort = () => {
      operation.cancelled = true;
      void add.cancel().catch(() => {});
    };
    signal?.addEventListener("abort", abort, { once: true });
    attachmentOperation.current = operation;
    attachmentBusyRef.current = true;
    setAttachmentView("adding");
    setAttachmentError(null);
    const currentOperation = () =>
      attachmentOperation.current === operation &&
      composerDraftScopeRef.current === requestedScope &&
      bridgeGenerationRef.current === requestedGeneration &&
      !operation.cancelled &&
      requestedAudience === attachmentAudience.current;
    try {
      // Ready grants from rejected sends yield when the user adds new files.
      const rejectedDrafts = localSubmissionsRef.current.filter(
        (entry) =>
          entry.reusableDraft &&
          entry.generation === requestedGeneration &&
          entry.draft.kind === "multimodal",
      );
      if (rejectedDrafts.length > 0) {
        const ids = new Set(rejectedDrafts.map((entry) => entry.operationId));
        setLocalSubmissions((entries) =>
          entries.map((entry) =>
            ids.has(entry.operationId) && entry.draft.kind === "multimodal"
              ? {
                  ...entry,
                  draft: draftWithoutAttachments(entry.draft, true),
                }
              : entry,
          ),
        );
        await releaseRejectedDraftAttachments(
          rejectedDrafts,
          requestedGeneration,
        );
        if (!currentOperation()) return;
      }
      const result = await add.run(source, (view) => {
        if (attachmentOperation.current === operation) setAttachmentView(view);
      });
      if (result.status === "cancelled") return;
      if (result.status === "rejected") {
        if (
          attachmentOperation.current === operation &&
          composerDraftScopeRef.current === requestedScope &&
          (result.reason === "cleanup_failed" || !operation.cancelled)
        )
          setAttachmentError(result.reason);
        return;
      }
      const current = target.currentDraft(targetId);
      if (!currentOperation() || !current) {
        const cleanup = await add.cancel();
        if (
          cleanup.status === "cleanup_failed" &&
          composerDraftScopeRef.current === requestedScope
        )
          setAttachmentError("cleanup_failed");
        return;
      }
      if (
        result.attachments.length > remainingAttachmentFiles(current, maxFiles)
      ) {
        const cleanup = await add.cancel();
        if (currentOperation())
          setAttachmentError(
            cleanup.status === "cleanup_failed"
              ? "cleanup_failed"
              : "too_many_files",
          );
        return;
      }
      const next: ComposerDraft = draftWithAttachments(
        current,
        reference
          ? result.attachments.map((item) => ({
              ...item,
              reference: {
                key: reference.file.key,
                detail: reference.detail,
                target:
                  source.kind === "workspace_file" ? source.target : undefined,
              },
            }))
          : result.attachments,
      );
      const handedOff = add.handoff(() => {
        if (!currentOperation() || !target.commitDraft(targetId, next))
          return false;
        composerDraftRef.current = next;
        return true;
      });
      if (!handedOff) {
        const cleanup = await add.cancel();
        if (
          cleanup.status === "cleanup_failed" &&
          composerDraftScopeRef.current === requestedScope
        )
          setAttachmentError("cleanup_failed");
      }
      return handedOff;
    } catch (error) {
      if (!(error instanceof AttachmentCleanupError) && currentOperation())
        setAttachmentError(errorText(error));
    } finally {
      signal?.removeEventListener("abort", abort);
      if (attachmentOperation.current === operation) {
        attachmentOperation.current = null;
        attachmentBusyRef.current = false;
        setAttachmentView(null);
        setAttachmentError((reason) =>
          reason === "input_busy" ? null : reason,
        );
      }
    }
  }
  droppedAttachmentHandlerRef.current = (paths) => {
    if (
      paths.length === 0 ||
      route !== "workbench" ||
      settingsOpen ||
      searchOpen
    )
      return;
    void addAttachments({ kind: "native_paths", paths });
  };
  useEffect(() => {
    if (!client.available()) return;
    return client.onFileDrop((paths) => {
      droppedAttachmentHandlerRef.current(paths);
    });
  }, [bridgeGeneration]);
  async function removeAttachment(token: string) {
    if (
      attachmentBusyRef.current ||
      bridgeUnavailable ||
      !taskCanCompose ||
      taskMutationDisabled
    )
      return;
    const target = newTaskDraftActive ? newTaskDrafts : taskDrafts;
    const targetId = newTaskDraftActive
      ? newTaskDraftId
      : (activeTask?.id ?? null);
    const requestedAudience = attachmentAudience.current;
    await attachmentRemoval.current.remove({
      generation: bridgeGenerationRef.current,
      targetId,
      token,
      target: {
        currentDraft: target.currentDraft,
        commitDraft: (id, next) => {
          if (!target.commitDraft(id, next)) return false;
          composerDraftRef.current = next;
          setAttachmentError(null);
          return true;
        },
      },
      release: (value) => client.releaseAttachment(value),
      unconfirmed: () => {
        if (attachmentAudience.current === requestedAudience)
          setAttachmentError("release_unconfirmed");
      },
      recover: async (generation) => {
        if (generation !== bridgeGenerationRef.current) return;
        taskDrafts.invalidateAttachments();
        newTaskDrafts.invalidateAttachments();
        await retryViewSynchronization({
          replaceConnection: true,
          expectedGeneration: generation,
        });
      },
    });
  }
  async function cancelRun() {
    if (bridgeUnavailable) return;
    const taskId = !newTaskDraftActive ? activeTask?.id : undefined;
    const scope = composerDraftScope;
    const generation = bridgeGenerationRef.current;
    const diagnosticSecurityEpoch = snapshot.securityEpoch;
    const controller = stopFeedbackController.current;
    if (controller.pending(scope, taskId ? activeTask : null)) return;
    const session = submissionSessions.current.get(`${generation}:${scope}`);
    if (!taskId && !session) return;
    if (taskId && cancelPendingTasks.current.has(taskId)) return;
    if (taskId) setCancelPendingForTask(taskId, true);
    const token = controller.begin(
      scope,
      taskId
        ? (snapshotStore.get()?.tasks.find((task) => task.id === taskId) ??
            null)
        : null,
      localSubmissionsRef.current
        .filter(
          (entry) =>
            entry.scope === scope &&
            entry.generation === generation &&
            ["submitting", "accepted", "unknown"].includes(entry.state),
        )
        .map((entry) => entry.operationId),
    );
    const current = () => bridgeGenerationRef.current === generation;
    const target = (id: string) => {
      if (current()) controller.target(token, id);
    };
    try {
      let localOnly = false;
      try {
        if (session) ({ localOnly } = await session.stop(target));
        else if (taskId) {
          await client.stopTask(taskId);
        }
      } catch (error) {
        if (!current()) return;
        controller.settle(
          token,
          error instanceof BridgeCommandTimeoutError ? "unknown" : "failed",
          diagnosticSecurityEpoch === snapshotStore.get()?.securityEpoch
            ? errorText(error)
            : undefined,
        );
        await refreshSnapshot().catch(() => undefined);
        return;
      }
      if (!current()) return;
      if (token.taskId && !localOnly) controller.settle(token, "awaiting");
      else controller.retire(token);
      await refreshSnapshot().catch(() => undefined);
    } finally {
      if (current() && taskId) setCancelPendingForTask(taskId, false);
    }
  }
  async function compactTask() {
    if (
      viewSyncFailed ||
      !bridgeReady ||
      !activeTask ||
      activeTask.compactBlocker !== null
    )
      return;
    const task = activeTask;
    // Held under the Task's key; what the compaction does after its answer
    // is as it was, until the Run moves (PR 13–15).
    await taskOperation.run(() => sendCompaction(task), {
      key: `task:${task.id}`,
    });
  }
  async function sendCompaction(task: NonNullable<typeof activeTask>) {
    const taskId = task.id;
    const feedbackToken = beginOperationFeedback(`compact:${taskId}`, {
      scope: "task",
      taskId,
    });
    try {
      const result = await client.compact(taskId, task.binding.epoch);
      if (!result.accepted) {
        await refreshSnapshot().catch(() => undefined);
        settleOperationFeedback(
          feedbackToken,
          attentionStatus(mutationReasonMessageId(result.reason), {
            scope: "task",
            taskId,
          }),
        );
        return;
      }
    } catch (error) {
      if (error instanceof BridgeCommandTimeoutError) {
        settleOperationFeedback(
          feedbackToken,
          attentionStatus(
            "feedback.unconfirmed",
            { scope: "task", taskId },
            {
              values: { operation: t("operation.compact") },
              diagnostic: errorText(error),
            },
          ),
          snapshot.securityEpoch,
        );
        await refreshCommittedView();
        return;
      }
      await refreshSnapshot().catch(() => undefined);
      settleOperationFeedback(
        feedbackToken,
        attentionStatus(
          "compact.start_failed",
          { scope: "task", taskId },
          { diagnostic: errorText(error) },
        ),
        snapshot.securityEpoch,
      );
      return;
    }
    settleOperationFeedback(feedbackToken, null);
    await refreshCommittedView();
  }
  function composerDraftFromRunInput(
    input: RunInputView,
  ): ComposerDraft | null {
    if (input.redacted) return null;
    if (input.kind === "text") return { kind: "text", text: input.text };
    // The attachments were consumed by the Run: their files are chosen again,
    // and a selected Skill comes back as a Skill draft holding the text.
    if (input.kind === "multimodal")
      return input.skill
        ? {
            kind: "skill",
            ...skillSelectionFromRunInput(input.skill),
            argumentValues: input.text ? [input.text] : [],
            attachmentsReloadRequired: true,
          }
        : {
            kind: "text",
            text: input.text ?? "",
            attachmentsReloadRequired: true,
          };
    return {
      kind: "skill",
      ...skillSelectionFromRunInput(input),
      argumentValues: input.argumentValues,
    };
  }
  function skillSelectionFromRunInput(
    input: RunInputSkillView,
  ): ComposerSkillSelection {
    const descriptor = skillCatalog.skills.find(
      (skill) => skill.skillId === input.skillId,
    );
    const confirmed =
      descriptor && skillCatalog.revision === input.catalogRevision;
    return {
      skillId: input.skillId,
      ...(confirmed ? { skillPolicyKey: descriptor.skillPolicyKey } : {}),
      invocationName: input.invocationName,
      displayName: input.displayName,
      catalogRevision: input.catalogRevision,
      selectionRevision: skillCatalog.selectionRevision ?? "0",
      argumentNames: confirmed ? descriptor.argumentNames : [],
      maxValues: confirmed
        ? Math.min(descriptor.maxValues, maxSkillArguments)
        : maxSkillArguments,
    };
  }
  async function refreshComposerSkillCatalog() {
    if (bridgeUnavailable) return;
    const workspace = personalComposerCatalog ? null : composerWorkspace;
    if (!personalComposerCatalog && !workspace) return;
    const key = `${bridgeGenerationRef.current}:${workspace ? `${workspace.id}:${workspace.epoch}` : "personal"}`;
    if (composerCatalogRefreshPending.current.has(key)) return;
    composerCatalogRefreshPending.current.add(key);
    const audience: StatusAudience = {
      scope: "workspace",
      workspaceId: workspace?.id ?? null,
    };
    const feedbackToken = beginOperationFeedback(
      `composer-catalog:${composerDraftScope}`,
      audience,
    );
    try {
      const result = workspace
        ? await client.workspaces.refreshSkillCatalog(
            workspace.id,
            workspace.epoch,
          )
        : await client.skills.refreshCatalog();
      if (!result.accepted && result.reason !== "catalog_loading") {
        settleOperationFeedback(
          feedbackToken,
          attentionStatus(mutationReasonMessageId(result.reason!), audience),
        );
        return;
      }
      settleOperationFeedback(feedbackToken, null);
      await refreshCommittedView();
    } catch (error) {
      await refreshSnapshot().catch(() => undefined);
      settleOperationFeedback(
        feedbackToken,
        attentionStatus("slash.catalog_refresh_failed", audience, {
          diagnostic: errorText(error),
        }),
        snapshot.securityEpoch,
      );
    } finally {
      composerCatalogRefreshPending.current.delete(key);
    }
  }
  function runSlashCommand(command: SlashCommandName) {
    switch (command) {
      case "new":
        navigation.beginNewTask();
        return;
      case "compact":
        void compactTask();
        return;
    }
  }
  const fileReferenceAudience = attachmentAudience.current;
  const fileReferenceAllowed =
    taskCanCompose &&
    !newTaskDraftActive &&
    snapshot.capabilities.attachments.enabled;
  const filesInConversation = useCallback(
    () =>
      activeTask
        ? conversationFiles(
            activeTask,
            taskPanel.workspaceFilesAvailable ? taskPanel.workspace : null,
          )
        : [],
    [activeTask, taskPanel.workspaceFilesAvailable, taskPanel.workspace],
  );

  async function chooseConversationFile(
    file: ConversationFile,
    detail: string,
    signal?: AbortSignal,
  ): Promise<FileReferenceResult> {
    const current = taskDraftActionContext.current;
    if (
      signal?.aborted ||
      !conversationFileReferable(file, {
        allowed: current.allowed,
        task: current.task,
        workspaces: current.workspaces,
        current: current.audience === fileReferenceAudience,
        scope: composerDraftScopeRef.current,
      })
    )
      return "edit_unavailable";
    const reports = attachmentErrorReports.current;
    if (!(await addAttachments(file.source, { file, detail }, signal)))
      // One place says why: the Composer, when it has already shown the
      // reason the attachment could not be added.
      return signal?.aborted
        ? "cancelled"
        : attachmentErrorReports.current !== reports
          ? "edit_reported"
          : "edit_unavailable";
    window.requestAnimationFrame(() => {
      if (
        taskDraftActionContext.current.audience === fileReferenceAudience &&
        taskDraftActionContext.current.allowed
      )
        composer.current?.focus();
    });
    return "edit_prepared";
  }
  function prepareFileReference(
    target: FileTarget,
    path: string,
    signal?: AbortSignal,
  ) {
    return chooseConversationFile(
      workspaceConversationFile(target, path),
      path,
      signal,
    );
  }
  const prepareFileReferenceRef = useRef(prepareFileReference);
  prepareFileReferenceRef.current = prepareFileReference;
  const fileMenuHandler = useMemo<FileMenuHandler>(
    () => ({
      connected: !bridgeUnavailable,
      canReference: fileReferenceAllowed,
      perform: (file, action, signal) =>
        performFileMenuAction(
          file,
          action,
          signal,
          runFileAction,
          prepareFileReferenceRef.current,
        ),
    }),
    [bridgeUnavailable, fileReferenceAllowed, runFileAction],
  );
  function prepareRetry(input: RunInputView, taskId: string, runId: string) {
    const current = taskDraftActionContext.current;
    const task = current.task;
    const run = task?.runs.at(-1);
    if (
      !current.allowed ||
      !current.prepareRunInput ||
      task?.id !== taskId ||
      composerDraftScopeRef.current !== `task:${taskId}` ||
      run?.id !== runId ||
      run.input !== input ||
      !run.terminal?.feedback.offerInputPreparation ||
      input.redacted
    )
      return;
    const draft = composerDraftRef.current;
    const audience = current.audience;
    const focusPreparedInput = () =>
      window.requestAnimationFrame(() => {
        if (attachmentAudience.current === audience) composer.current?.focus();
      });
    if (input.kind === "skill") {
      if (composerDraftHasContent(draft)) {
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.draft_preserved", {
            scope: "task",
            taskId,
          }),
        );
      } else {
        const reusable = composerDraftFromRunInput(input);
        if (reusable) {
          updateComposerDraft(reusable);
          observeLocalFeedback(
            `prepare-retry:${taskId}`,
            quietStatus("run.retry_prepared", {
              scope: "task",
              taskId,
            }),
          );
        } else {
          observeLocalFeedback(
            `prepare-retry:${taskId}`,
            attentionStatus("mutation.reason.stale_catalog", {
              scope: "task",
              taskId,
            }),
          );
        }
      }
      focusPreparedInput();
      return;
    }
    if (input.kind === "multimodal") {
      if (composerDraftHasContent(draft)) {
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.draft_preserved", {
            scope: "task",
            taskId,
          }),
        );
      } else {
        const reusable = composerDraftFromRunInput(input);
        if (reusable) updateComposerDraft(reusable);
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.retry_prepared", {
            scope: "task",
            taskId,
          }),
        );
      }
      focusPreparedInput();
      return;
    }
    const prepared = prepareRetryDraft(draft, input.text);
    switch (prepared.kind) {
      case "prepared":
        updateComposerDraft(prepared.draft);
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.retry_prepared", {
            scope: "task",
            taskId,
          }),
        );
        break;
      case "preserved":
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.draft_preserved", {
            scope: "task",
            taskId,
          }),
        );
        break;
      case "too_long":
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          attentionStatus("run.retry_too_long", {
            scope: "task",
            taskId,
          }),
        );
        break;
    }
    focusPreparedInput();
  }
  const connectionShellStatus = statuses.entries.connection;
  const connectionFailure = connectionFailurePresentation(
    connectionShellStatus,
  );
  if (rootRenderBlockReason === "bootstrap_failed")
    return (
      <ConnectionFailureScreen
        titleId={connectionFailure.titleId}
        helpId={connectionFailure.helpId}
        sourceId={connectionShellStatus?.sourceId}
        diagnostic={connectionShellStatus?.diagnostic}
        retryable={connectionFailure.retryable}
        retrying={connectionBusy}
        onRetry={() => void retryViewSynchronization()}
      />
    );
  const currentTaskState = activeTask ? taskDisplayState(activeTask) : null;
  const currentTaskStatus = !currentTaskState
    ? t(newTaskDraftActive ? "task.new" : "task.open")
    : currentTaskState.kind === "permission_review"
      ? t("task.phase.reviewing")
      : currentTaskState.kind === "phase"
        ? t(`task.phase.${currentTaskState.value}`)
        : currentTaskState.kind === "compact_phase"
          ? t(`compact.phase.${currentTaskState.value}`)
          : currentTaskState.kind === "recovery"
            ? t("run.preparing")
            : currentTaskState.kind === "lifecycle"
              ? t(`task.lifecycle.${currentTaskState.value}`)
              : currentTaskState.kind === "archived"
                ? t("task.archived")
                : currentTaskState.kind === "outcome"
                  ? t(`outcome.${currentTaskState.value}`)
                  : t("task.ready");
  const connectorName = (namespace: string) =>
    snapshot.mcp?.servers.find((server) => server.namespace === namespace)
      ?.displayName ?? null;
  const activeTaskTitle = activeTask
    ? activeTask.title || t("task.item", { id: activeTask.id })
    : selectedTaskSummary?.title ||
      t(newTaskDraftActive ? "task.new" : "task.open");
  const slashCommands: SlashCommandState[] = resolveSlashCommandStates({
    newTaskDraftActive,
    bridgeUnavailable,
    taskMutationDisabled,
    task: activeTask,
  });
  const commandBarFeedback = selectCommandBarFeedback(statuses);
  if (
    connectionBusy &&
    connectionShellStatus &&
    !commandBarFeedback.includes(connectionShellStatus)
  )
    commandBarFeedback.unshift(connectionShellStatus);
  const commandBarStatus = commandBarFeedback[0] ?? null;
  const visibleSubmissions = localSubmissions.filter(
    (entry) =>
      (newTaskDraftActive
        ? entry.scope === composerDraftScope
        : entry.taskId === appState.activeTaskId) &&
      !taskHasSubmission(activeTask ?? undefined, entry.operationId),
  );
  const localReadingInputs = visibleSubmissions.map((entry) => ({
    operationId: entry.operationId,
    anchor: entry.anchor,
    content: (
      <UserInputMessage
        className="local-input-submissions"
        operationId={entry.operationId}
        key={entry.operationId}
        notice={
          <>
            <p className="projection-note">
              {t(
                entry.state === "submitting"
                  ? "input.submitting"
                  : entry.state === "accepted"
                    ? "input.waiting"
                    : entry.state === "unknown"
                      ? "input.unknown"
                      : entry.state === "cancelled"
                        ? "input.cancelled"
                        : "input.unexecuted",
              )}
            </p>
            {entry.reason && (
              <p className="projection-note">
                {t(mutationReasonMessageId(entry.reason), {
                  task:
                    snapshot.taskIndex.find(
                      (task) => task.id === entry.blockingTaskId,
                    )?.title ||
                    entry.blockingTaskId ||
                    "",
                })}
              </p>
            )}
            {entry.inputSize && (
              <p className="projection-note">
                {t("input.size_limit", entry.inputSize)}
              </p>
            )}
            {(entry.state === "failed" || entry.state === "cancelled") && (
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => {
                  if (!composerDraftHasContent(composerDraftRef.current)) {
                    updateComposerDraft(
                      entry.draft.kind === "multimodal" && !entry.reusableDraft
                        ? draftWithoutAttachments(entry.draft, true)
                        : entry.draft,
                    );
                    if (entry.reusableDraft)
                      setLocalSubmissions((items) =>
                        items.filter(
                          (item) => item.operationId !== entry.operationId,
                        ),
                      );
                  }
                  composer.current?.focus();
                }}
              >
                {t(
                  entry.reason === "combined_input_too_large"
                    ? "run.review_draft"
                    : "run.prepare_retry",
                )}
              </Button>
            )}
          </>
        }
      >
        {entry.draft.kind === "skill" ? (
          <SkillMessageBody skill={entry.draft} />
        ) : entry.draft.kind === "multimodal" && entry.draft.skill ? (
          <SkillMessageBody
            skill={{
              ...entry.draft.skill,
              argumentValues: entry.draft.text ? [entry.draft.text] : [],
            }}
          />
        ) : (
          <div className="task-input-copy">{entry.draft.text}</div>
        )}
        {entry.draft.kind === "multimodal" &&
          entry.draft.attachments.map((attachment) => (
            <p key={attachment.token}>{attachment.displayName}</p>
          ))}
      </UserInputMessage>
    ),
  }));
  const pendingMessages = localReadingInputs.length ? (
    <>{localReadingInputs.map((item) => item.content)}</>
  ) : null;
  const currentStopFeedback = stopFeedback.find((entry) =>
    newTaskDraftActive
      ? entry.scope === composerDraftScope
      : entry.taskId === activeTask?.id,
  );
  const stopRequestPending = stopFeedbackController.current.pending(
    composerDraftScope,
    newTaskDraftActive ? null : activeTask,
  );
  const workspaceSelectionFeedback =
    statuses.entries[`workspace:selection:${composerDraftScope}`];
  const taskOperationFeedback = Object.values(statuses.entries).filter(
    (entry) =>
      entry?.local &&
      !entry.key.startsWith("task:project:") &&
      entry.audience.scope === "task" &&
      entry.audience.taskId === activeTask?.id,
  );
  const composerCatalogFeedback =
    statuses.entries[`composer-catalog:${composerDraftScope}`];
  const modelsCatalogFeedback = statuses.entries["models:catalog"];
  const historyTaskId = newTaskDraftActive ? null : activeTask?.id;
  function composerHistoryIsCurrent() {
    const latest = snapshotStore.get();
    return Boolean(
      historyTaskId &&
      composerDraftScopeRef.current === composerDraftScope &&
      bridgeGenerationRef.current === bridgeGeneration &&
      latest?.securityEpoch === snapshot.securityEpoch &&
      latest?.historyEpoch === snapshot.historyEpoch &&
      latest?.taskIndex.some(
        (task) =>
          task.id === historyTaskId &&
          !task.archived &&
          task.lifecycle === "open" &&
          task.deletionStatus !== "deleting",
      ),
    );
  }
  const composerInputHistory =
    historyTaskId && !bridgeUnavailable
      ? {
          currentDraft: () =>
            composerHistoryIsCurrent()
              ? taskDrafts.currentDraft(historyTaskId)
              : null,
          commitDraft: (draft: ComposerDraft) =>
            composerHistoryIsCurrent() &&
            taskDrafts.commitDraft(historyTaskId, draft),
          load: () => {
            const initial = snapshotStore.get();
            const draft = taskDrafts.currentDraft(historyTaskId);
            if (!initial || !draft)
              return Promise.reject(new Error("Input history unavailable"));
            return inputHistoryReader.load(
              initial,
              historyTaskId,
              (scope) => client.fetchSnapshot(scope),
              () =>
                composerHistoryIsCurrent() &&
                taskDrafts.currentDraft(historyTaskId) === draft,
            );
          },
        }
      : undefined;
  const handoffStatus =
    handoffNotice ??
    (handoff?.pendingWorkspace
      ? "handoff.pending"
      : !outgoingDraft
        ? "handoff.quote_failed"
        : handoff && !composerWorkspace
          ? "handoff.workdir"
          : null);
  const originalMessage = handoff
    ? newTaskDrafts.originalMessage(handoffDraftKey(handoff.operationId))
    : undefined;
  const composerLocked = Boolean(
    handoffLocked ||
    // The stored draft is still on its way: editing now would replace it.
    !(newTaskDraftActive ? newTaskDrafts.ready : taskDrafts.ready) ||
    (selectedTaskSummary &&
      (selectedTaskSummary.archived ||
        selectedTaskSummary.deletionStatus === "deleting" ||
        selectedTaskSummary.lifecycle === "closing")),
  );
  const composerFooter = (
    <>
      {activeTask?.sessionCloseRetryAvailable && (
        <div>
          <p className="projection-note" role="status">
            {t("input.session_close_failed")}
          </p>
          <Button
            type="button"
            size="sm"
            variant="secondary"
            disabled={bridgeUnavailable}
            onClick={() =>
              void retryFailedSessionClose(
                activeTask.id,
                activeTask.binding.epoch,
              )
            }
          >
            {t("input.retry_session_close")}
          </Button>
        </div>
      )}
      {activeTask?.lifecycle === "open" && activeTask.modelInputBlocker && (
        <div>
          <p className="projection-note" role="status">
            {t(mutationReasonMessageId(activeTask.modelInputBlocker))}
          </p>
          {activeTask.modelInputBlocker === "models_catalog_failed" && (
            <Button
              type="button"
              size="sm"
              variant="secondary"
              disabled={bridgeUnavailable}
              onClick={() => runModelSetupAction("refresh")}
            >
              {t("input.retry_models_catalog")}
            </Button>
          )}
        </div>
      )}
      {[
        ...taskOperationFeedback,
        composerCatalogFeedback,
        modelsCatalogFeedback,
      ].map((entry) =>
        entry && entry.tone === "attention" && !entry.dismissed ? (
          <FeedbackNotice
            key={`${statuses.epoch}:${entry.key}:${entry.cycle}`}
            title={t(entry.id, entry.values)}
            detailsLabel={t("feedback.details")}
            dismissLabel={t("feedback.dismiss")}
            onDismiss={() => {
              updateFeedbackState((current) =>
                dismissFeedback(current, entry.key, entry.cycle),
              );
              window.requestAnimationFrame(() => composer.current?.focus());
            }}
          />
        ) : null,
      )}
      {currentStopFeedback &&
        !(
          stopRequestPending &&
          currentStopFeedback.runId === activeTask?.currentRunId &&
          activeTask?.currentRunPhase
        ) && (
          <p className="projection-note task-stop-feedback" role="status">
            {t(
              currentStopFeedback.phase === "requesting" ||
                currentStopFeedback.phase === "awaiting"
                ? "run.activity.requesting_stop"
                : currentStopFeedback.phase === "failed"
                  ? "run.stop_failed"
                  : "run.stop_unconfirmed",
            )}
          </p>
        )}
      {activeTask && (
        <ConversationContext key={activeTask.id} context={activeTask.context} />
      )}
      {handoffStatus && (
        <div className="inbox-handoff-row" role="status">
          {t(handoffStatus)}
          {handoff?.pendingWorkspace && (
            <Button
              size="sm"
              variant="secondary"
              disabled={handoffBusy || bridgeUnavailable}
              onClick={() => void reconcileDraft()}
            >
              {t("handoff.check")}
            </Button>
          )}
        </div>
      )}
      <SkillReadFailure scope={composerSkills} />
      <ComposerFooter
        onOpenConnectors={() => navigation.openAppPage("mcp")}
        contextHeader={
          handoff && (
            <>
              <div className="composer-task-source">
                <span>{t("handoff.source_task")}</span>
                {handoff.title && (
                  <span
                    className="composer-task-source-title"
                    title={handoff.title}
                  >
                    {handoff.title}
                  </span>
                )}
                <span>
                  {t("inbox.item_number", { id: handoff.source.canonical })}
                </span>
                {originalMessage && (
                  <label className="composer-source-quote">
                    <input
                      type="checkbox"
                      checked={originalMessage.included}
                      disabled={handoffLocked || !taskCanCompose}
                      onChange={(event) => {
                        newTaskDrafts.setOriginalMessage(
                          handoffDraftKey(handoff.operationId),
                          {
                            ...originalMessage,
                            included: event.currentTarget.checked,
                          },
                        );
                        setHandoffNotice(null);
                      }}
                    />
                    {t("handoff.quote")}
                  </label>
                )}
              </div>
              {originalMessage?.included && (
                <blockquote className="composer-source-preview">
                  {originalMessage.quote}
                </blockquote>
              )}
            </>
          )
        }
        modelTriggerRef={composerModelTrigger}
        modelMenuActions={
          modelOwner
            ? {
                add: () => setQuickModelOwner(modelOwner),
                manage: manageModels,
              }
            : undefined
        }
        textareaRef={composer}
        sendDisabledReason={inputDisabledReason}
        approvalModeControl={
          newTaskDraftActive ? (
            <NewTaskApprovalModeMenu
              approvalModes={
                snapshot.capabilities.permissionProfiles
                  ? snapshot.permissions.availableModes
                  : []
              }
              approvalMode={newTaskApprovalMode}
              disabled={appMutationDisabled}
              onApprovalModeChange={setNewTaskApprovalOverride}
            />
          ) : activeTask ? (
            <ApprovalModeMenu
              task={activeTask}
              request={approvals.request(activeTask.id)}
              disabled={bridgeUnavailable}
              onSelect={(mode) => void approvals.setMode(activeTask, mode)}
              onRefresh={() => void approvals.refreshMode(activeTask)}
            />
          ) : null
        }
        archived={Boolean(activeTask?.archived)}
        closing={activeTask?.lifecycle === "closing"}
        unavailable={Boolean(
          activeTask &&
          activeTask.lifecycle === "open" &&
          !activeTask.modelInputBlocker &&
          !activeTask.continuationAvailable &&
          (activeTask.continuationUnavailableReason !== "runtime_unavailable" ||
            !activeTask.inputAcceptance.available),
        )}
        unavailableReason={activeTask?.continuationUnavailableReason ?? null}
        draft={currentComposerDraft}
        draftScope={`${bridgeGeneration}:${snapshot.securityEpoch}:${snapshot.historyEpoch}:${composerDraftScope}`}
        inputHistory={composerInputHistory}
        referenceFiles={fileReferenceAllowed ? filesInConversation : undefined}
        onChooseReference={(file, detail) =>
          void chooseConversationFile(file, detail)
        }
        onLoadEarlierFiles={
          nextHistoryCursor && !historyLoading
            ? () => {
                if (activeTask) {
                  const goal = earlierHistoryGoal(
                    snapshot,
                    activeTask.id,
                    nextHistoryCursor,
                  );
                  if (goal) retainTaskHistory(goal.taskId, goal.oldestRunId);
                }
              }
            : undefined
        }
        loadingEarlierFiles={historyLoading}
        attachmentsEnabled={snapshot.capabilities.attachments.enabled}
        attachmentMaxFileBytes={snapshot.capabilities.attachments.maxFileBytes}
        attachmentBusy={attachmentBusy}
        pendingFiles={
          attachmentView === "adding" &&
          attachmentOperation.current?.scope === composerDraftScope
            ? attachmentOperation.current.pendingFiles
            : undefined
        }
        attachmentCancelling={attachmentView === "cancelling"}
        attachmentRemoving={attachmentRemoving}
        attachmentError={attachmentError}
        attachmentModelWarning={attachmentModelWarning}
        skillCatalog={skillCatalog}
        slashCommands={slashCommands}
        composeDisabled={composerLocked}
        attachmentActionsDisabled={bridgeUnavailable}
        canSubmit={canSubmit}
        runInFlight={Boolean(taskCanCompose && taskOperationInFlight)}
        accessRequired={Boolean(
          newTaskDraftActive &&
          composerWorkspace &&
          composerWorkspace.authorization !== "available",
        )}
        workspaceLabel={
          composerWorkspace?.displayName || composerWorkspaceTitle
        }
        workspaceTitle={composerWorkspaceTitle}
        workspaceDiagnostic={composerCatalogFeedback?.diagnostic}
        workspaceNotice={
          workspaceSelectionFeedback?.tone === "attention" &&
          !workspaceSelectionFeedback.dismissed ? (
            <div
              className="composer-workspace-notice"
              key={workspaceSelectionFeedback.cycle}
            >
              <p>
                {t(
                  workspaceSelectionFeedback.id,
                  workspaceSelectionFeedback.values,
                )}
              </p>
              {workspaceSelectionFeedback.id !==
                "workspace.directory_capacity" &&
                workspaceSelectionFeedback.diagnostic && (
                  <details>
                    <summary>{t("feedback.details")}</summary>
                    <pre>{workspaceSelectionFeedback.diagnostic}</pre>
                  </details>
                )}
            </div>
          ) : undefined
        }
        workspaceOptions={[
          {
            id: automaticWorkspaceOptionId,
            label: t("workspace.automatic_directory"),
            triggerLabel: t("workspace.select"),
            authorization: "available" as const,
            disabled:
              Boolean(handoff) || !snapshot.capabilities.automaticWorkspaces,
          },
          ...projects.map((workspace) => ({
            path: workspace.redacted ? undefined : workspace.canonicalRoot,
            id: workspace.id,
            label: workspace.displayName || workspace.canonicalRoot,
            authorization: workspace.authorization,
          })),
        ]}
        selectedWorkspaceOptionId={
          newTaskDraftActive
            ? (draftDirectoryId ?? automaticWorkspaceOptionId)
            : ""
        }
        workspaceEditable={newTaskDraftActive}
        workspaceSelectionPending={taskIdentityPending || handoffLocked}
        modelLabel={
          newTaskDraftActive
            ? modelSetup.notice?.action === "start" &&
              !newTaskModelState.selectedModelLabel
              ? t("model_setup.unconfigured")
              : selectedModelLabel
            : taskModelLabel || null
        }
        modelOptions={
          newTaskDraftActive
            ? newTaskModelState.options
            : taskModelPolicy.showsSelector
              ? taskModelOptions
              : []
        }
        selectedModelId={
          newTaskDraftActive
            ? newTaskModelState.selectedModelId
            : displayedTaskModelId
        }
        modelEditable={
          newTaskDraftActive
            ? newTaskModelState.editable &&
              !taskIdentityPending &&
              !handoffLocked
            : taskModelPolicy.showsSelector
        }
        modelSelectionDisabled={
          handoffLocked ||
          bridgeUnavailable ||
          (newTaskDraftActive
            ? newTaskModelState.options.length === 0
            : taskModelOptions.length === 0 || !taskModelPolicy.selectable)
        }
        modelSelectionPending={
          newTaskDraftActive
            ? newTaskModelState.options.length === 0 &&
              snapshot.models.operation === "refreshing_catalog"
            : taskModelPolicy.pending
        }
        modelContextTitle={
          modelSetup.notice
            ? t(modelSetupMessage(modelSetup.notice))
            : newTaskDraftActive &&
                newTaskRequestedModel !== null &&
                !newTaskModelState.valid
              ? t("settings.new_task_model_invalid")
              : activeTask?.modelIntent?.state === "outcome_unknown"
                ? t("mutation.reason.persistence_outcome_unknown")
                : newTaskDraftActive
                  ? undefined
                  : t(
                      taskModelPolicy.selectable &&
                        taskModelOptions.length === 0
                        ? "settings.task_model_catalog_unavailable"
                        : taskModelSelectionMessageId(
                            activeTask?.modelSelectionAvailability,
                          ),
                    )
        }
        modelNotice={
          <ModelSetupNotices
            setup={modelSetup}
            onAction={runModelSetupAction}
          />
        }
        actionDisabled={appMutationDisabled || workspaceChoosing}
        stopAction={
          taskOperationInFlight || localSubmissionCount > 0 ? "run" : null
        }
        stopDisabled={
          bridgeUnavailable ||
          stopRequestPending ||
          Boolean(activeTask && activeTask.id in cancelPending) ||
          Boolean(
            activeTask?.currentRunPhase === "stopping" &&
            !activeTask.inputSubmissions.some(
              (record) => record.state === "waiting",
            ) &&
            localSubmissionCount === 0,
          )
        }
        onDraftChange={updateComposerDraft}
        onChooseAttachments={() => void addAttachments()}
        onDropFiles={(files) => {
          if (
            client.attachmentInputMode === "file_bytes" &&
            route === "workbench" &&
            !settingsOpen &&
            !searchOpen
          )
            void addAttachments({ kind: "file_bytes", files });
        }}
        onPasteImages={(files) => {
          if (route === "workbench" && !settingsOpen && !searchOpen)
            void addAttachments({ kind: "file_bytes", files });
        }}
        onCancelAttachments={
          attachmentOperation.current && attachmentView === "adding"
            ? () => {
                const operation = attachmentOperation.current;
                if (!operation) return;
                operation.cancelled = true;
                void operation.add.cancel().catch(() => undefined);
              }
            : undefined
        }
        onRemoveAttachment={(token) => void removeAttachment(token)}
        loadAttachmentThumbnail={loadAttachmentThumbnail}
        securityEpoch={snapshot.securityEpoch}
        onOpenAttachment={(attachment, opener) => {
          attachmentViewerOpener.current = opener;
          setAttachmentViewer({
            media: { kind: "draftAttachment", token: attachment.token },
            name: attachment.displayName,
          });
        }}
        onSubmit={() => void submitRun()}
        onStop={() => void cancelRun()}
        onSlashCommand={runSlashCommand}
        onRefreshSkillCatalog={() => void refreshComposerSkillCatalog()}
        onConfirmAccess={() => void chooseWorkspaceForDraft()}
        onSelectWorkspace={(workspaceId) => setDraftWorkspaceById(workspaceId)}
        onSelectModel={(id) => {
          if (newTaskDraftActive) {
            const option = newTaskModelState.options.find(
              (candidate) => candidate.selectionId === id,
            );
            if (option && beginDraftContextChange()) {
              retireUnknownDraftSubmission();
              if (handoff) {
                try {
                  rememberHandoff({ ...handoff, model: option.modelRef });
                } catch {
                  setHandoffNotice("handoff.store_failed");
                  return;
                }
              }
              setNewTaskRequestedModel(option.modelRef);
            }
            return;
          }
          void selectModelForTask(id);
        }}
        reasoningEffort={composerModelOption?.reasoningEffort ?? null}
        reasoningEffortPending={reasoningEffort.pending}
        onSelectReasoningEffort={(effort) =>
          void reasoningEffort.select(composerModelOption, effort)
        }
      />
    </>
  );
  const pendingLocator =
    taskPanel.task?.pendingUi && taskPanel.task.signal === "attention" ? (
      <button
        type="button"
        className="task-attention-locator focus-ring"
        aria-label={t("inspector.needs_attention")}
        title={t("inspector.needs_attention")}
        onClick={focusPendingFromTaskPanel}
      >
        <Icon name="warning" />
        <span>{t("inspector.needs_attention")}</span>
      </button>
    ) : null;
  const shell = (
    <AppShell
      taskTitle={
        settingsOpen
          ? t("settings.title")
          : route === "skills"
            ? t("plugins.title")
            : route === "mcp"
              ? t("plugins.title")
              : route === "scheduled-tasks"
                ? t("scheduled.title")
                : activeTaskTitle
      }
      contextVisible={
        !settingsOpen && route === "workbench" && activeTask !== null
      }
      headerActions={
        !settingsOpen && route === "workbench" ? (
          <>
            {pendingLocator}
            {activeTask && (
              <button
                type="button"
                className="icon-button focus-ring"
                aria-label={t("report.report_problem")}
                title={t("report.report_problem")}
                disabled={bridgeUnavailable}
                onClick={() =>
                  feedback.open(
                    taskProblemRequest(activeTask, t, connectorName),
                  )
                }
              >
                <Icon name="report" />
              </button>
            )}
            {activeTask && (
              <TaskInformation
                key={activeTask.id}
                task={activeTask}
                models={snapshot.models}
                workspaceDirectory={
                  <TaskWorkspaceDirectory workspace={composerWorkspace} />
                }
                workspaceDiagnostic={composerCatalogFeedback?.diagnostic}
                permissionProfilesEnabled={
                  snapshot.capabilities.permissionProfiles
                }
                diagnostics={
                  taskOperationFeedback.some((entry) => entry?.diagnostic) ||
                  currentStopFeedback?.diagnostic ? (
                    <DiagnosticDisclosure
                      label={t("task.operation_diagnostics")}
                    >
                      {currentStopFeedback?.diagnostic && (
                        <pre className="feedback-notice-details">
                          {currentStopFeedback.diagnostic}
                        </pre>
                      )}
                      {taskOperationFeedback.map((entry) =>
                        entry?.diagnostic ? (
                          <pre
                            className="feedback-notice-details"
                            key={entry.key}
                          >
                            {entry.diagnostic}
                          </pre>
                        ) : null,
                      )}
                    </DiagnosticDisclosure>
                  ) : null
                }
              />
            )}
          </>
        ) : null
      }
      onSearch={navigation.openSearch}
      onNewTask={
        showingNewTaskDraft || inboxOpen ? undefined : navigation.beginNewTask
      }
      newTaskDisabled={bridgeUnavailable}
      searchButtonRef={searchButton}
      taskStageRef={taskStage}
      taskStageLabel={
        route === "workbench" && selectedTaskSummary
          ? activeTaskTitle
          : undefined
      }
      attentionNotice={
        commandBarFeedback.length > 1
          ? t("feedback.open", { count: String(commandBarFeedback.length) })
          : connectionBusy
            ? t("connection.sync_retrying")
            : commandBarStatus
              ? commandBarStatus.audience.scope === "account"
                ? t("feedback.account")
                : t(commandBarStatus.id, commandBarStatus.values)
              : null
      }
      attentionAnnouncement={
        statuses.announcement
          ? {
              key: statuses.announcement.sequence,
              text: t(
                statuses.announcement.status.id,
                statuses.announcement.status.values,
              ),
            }
          : null
      }
      attentionBusy={connectionBusy}
      attentionContent={
        <div className="feedback-list">
          {commandBarFeedback.map((entry) =>
            entry.audience.scope === "account" ? (
              <Button
                key={entry.key}
                type="button"
                variant="secondary"
                size="sm"
                onClick={() => navigation.openSettings("account")}
              >
                {t("feedback.account")}
              </Button>
            ) : (
              <FeedbackNotice
                key={`${statuses.epoch}:${entry.key}:${entry.cycle}`}
                title={t(entry.id, entry.values)}
                message={
                  entry.audience.scope === "connection" && !connectionBusy
                    ? t(connectionFailurePresentation(entry).helpId)
                    : undefined
                }
                diagnostic={
                  entry.diagnostic
                    ? `${entry.sourceId ? `${t(entry.sourceId)}: ` : ""}${entry.diagnostic}`
                    : undefined
                }
                detailsLabel={t("feedback.details")}
                pending={
                  entry.audience.scope === "connection" && connectionBusy
                }
                actions={
                  (entry.audience.scope === "connection" &&
                    connectionFailurePresentation(entry).retryable) ||
                  entry.diagnostic ? (
                    <>
                      {entry.audience.scope === "connection" &&
                        connectionFailurePresentation(entry).retryable && (
                          <Button
                            type="button"
                            variant="secondary"
                            size="sm"
                            disabled={connectionBusy}
                            onClick={() => void retryViewSynchronization()}
                          >
                            {t("connection.retry_sync")}
                          </Button>
                        )}
                      {entry.diagnostic && (
                        <Button
                          type="button"
                          variant="secondary"
                          size="sm"
                          onClick={() =>
                            feedback.open({
                              kind: "error",
                              diagnostics: {
                                source: "connection",
                                code: entry.id,
                              },
                            })
                          }
                        >
                          {t("report.report_error")}
                        </Button>
                      )}
                    </>
                  ) : undefined
                }
              />
            ),
          )}
        </div>
      }
      navigation={(dismissDrawer) => (
        <div className="primary-sidebar">
          <nav className="primary-navigation" aria-label={t("app.navigation")}>
            <WorkbenchNavigationItem
              active={route === "workbench"}
              onOpen={() => {
                navigation.openAppPage("workbench");
                dismissDrawer();
              }}
            />
            {inboxAvailable && (
              <MessageNavigationItem
                active={inboxOpen}
                unread={inboxUnread(snapshot.inbox)}
                onOpen={() => navigation.openAppPage("inbox")}
              />
            )}
            {(
              [
                ["skills", "plugins.title", "skills"],
                ["scheduled-tasks", "scheduled.title", "scheduled-tasks"],
              ] as const
            ).map(([destination, label, icon]) => {
              if (
                destination === "scheduled-tasks" &&
                snapshot.capabilities.scheduledTaskPersistenceHealth ===
                  "unavailable"
              )
                return null;
              return (
                <Tooltip.Root key={destination}>
                  <Tooltip.Trigger
                    type="button"
                    className="primary-navigation-item focus-ring"
                    aria-label={t(label)}
                    aria-current={
                      route === destination ||
                      (destination === "skills" && route === "mcp")
                        ? "page"
                        : undefined
                    }
                    onClick={() => {
                      navigation.openAppPage(
                        destination === "skills" && route === "mcp"
                          ? "mcp"
                          : destination,
                      );
                      dismissDrawer();
                    }}
                  >
                    <Icon name={icon} />
                    <span
                      className="primary-navigation-label"
                      aria-hidden="true"
                    >
                      {t(label)}
                    </span>
                  </Tooltip.Trigger>
                  <Tooltip.Portal>
                    <Tooltip.Positioner side="right">
                      <Tooltip.Popup>{t(label)}</Tooltip.Popup>
                    </Tooltip.Positioner>
                  </Tooltip.Portal>
                </Tooltip.Root>
              );
            })}
          </nav>
          <AccountIdentity
            account={snapshot.account}
            metaskStopTargets={snapshot.metaskStopTargets}
            updates={snapshot.updates}
            updateControls={updateControls}
            active={settingsOpen}
            disabled={bridgeUnavailable || accountBusy}
            cancelDisabled={viewSyncFailed || !bridgeReady || accountCancelBusy}
            onOpenSettings={navigation.openSettings}
            onBeginLogin={account.beginLogin}
            onRetryRefresh={account.retryRefresh}
            onCancel={account.cancel}
            onLogout={account.logout}
            onFeedback={feedback.suggest}
          />
        </div>
      )}
      leftPanelKind={inboxOpen ? "conversations" : "tasks"}
      left={
        route === "skills" || route === "mcp" || route === "scheduled-tasks"
          ? null
          : (dismissDrawer) => (
              <div className="sidebar-primary">
                {!inboxOpen && (
                  <button
                    type="button"
                    className="sidebar-action sidebar-new-task focus-ring"
                    data-active={showingNewTaskDraft}
                    disabled={bridgeUnavailable}
                    onClick={() => {
                      dismissDrawer();
                      navigation.beginNewTask();
                    }}
                  >
                    <Icon name="new-task" />
                    <span>{t("task.new")}</span>
                  </button>
                )}
                <div
                  className={
                    inboxOpen
                      ? "sidebar-navigation sidebar-inbox-navigation"
                      : "sidebar-navigation"
                  }
                >
                  {inboxOpen ? (
                    <InboxSidebar
                      inbox={snapshot.inbox}
                      controller={inboxPage}
                      onSelected={dismissDrawer}
                    />
                  ) : (
                    <>
                      <TaskHistoryRecovery
                        capabilities={snapshot.capabilities}
                        revision={snapshot.revision}
                      />
                      <TaskList
                        key={bridgeGeneration}
                        tasks={navigableTaskItems}
                        workspaces={snapshot.workspaces}
                        activeTaskId={
                          route === "workbench" ? appState.activeTaskId : null
                        }
                        suppressedCompletionTaskId={suppressedCompletionTaskId}
                        onSelectTask={(id) => {
                          navigation.openTask(id);
                          dismissDrawer();
                        }}
                        onTaskAction={taskList.act}
                        onSetProject={taskList.setProject}
                        onSetTaskPinned={(task, pinned) =>
                          void taskList.setPinned(task, pinned)
                        }
                        renderProjectFeedback={(task) => (
                          <TaskProjectFeedback task={task} />
                        )}
                        onAddProject={() => void workspaceChoices.addProject()}
                        // Add project and the draft's directory choice take
                        // turns under `workspace.choose`: while one is in
                        // flight, the button would do nothing.
                        addProjectDisabled={workspaceChoosing}
                        addProjectNotice={<AddProjectNotice />}
                        renderWorkspaceHeading={(workspace, heading) => (
                          <ProjectHeading
                            workspace={workspace}
                            onNewTask={() => {
                              dismissDrawer();
                              navigation.openNewTaskDraft(workspace.id);
                            }}
                          >
                            {heading}
                          </ProjectHeading>
                        )}
                        taskMutationDisabled={appMutationDisabled}
                        // A Task's rename, archive and deletion wait while
                        // another of its operations holds `task:<id>`.
                        taskHeld={(taskId) =>
                          taskOperationPending(`task:${taskId}`)
                        }
                        synchronized={!bridgeUnavailable}
                        retainedTaskCount={Number(
                          snapshot.capabilities.retainedTaskHistoryCount,
                        )}
                      />
                    </>
                  )}
                </div>
              </div>
            )
      }
      rightPanelOpen={taskPanel.open && !settingsOpen && !inboxOpen}
      rightPanelToggleRef={taskPanel.toggleRef}
      onTaskStageExposureChange={setTaskStageExposed}
      onToggleRightPanel={taskPanel.toggle}
      onDismissRightPanel={taskPanel.dismiss}
      rightPanel={
        !settingsOpen && !inboxOpen ? (
          <TaskSidePanel
            panel={taskPanel}
            attention={pendingLocator}
            webLink={markdownWebLink}
            outputs={
              taskPanel.task?.conversationOutputs ? (
                <RunOutputs
                  outputs={taskPanel.task.conversationOutputs}
                  loadPreview={loadFilePreview}
                  taskId={taskPanel.task.id}
                  disabled={bridgeUnavailable}
                  onPreview={
                    taskPanel.workspaceFilesAvailable
                      ? taskPanel.openWorkspaceFile
                      : undefined
                  }
                  describe={describeFile}
                />
              ) : null
            }
          />
        ) : null
      }
      overlay={
        settingsOpen ? (
          <Settings
            snapshot={snapshot}
            focusTarget={settingsFocus}
            onBack={navigation.closeSettings}
            legacyImport={
              <LegacyImportSettingsRow
                control={legacyImport}
                disabled={bridgeUnavailable}
              />
            }
            automaticErrorReports={{
              enabled: feedback.automaticErrorReports,
              set: feedback.setAutomaticErrorReports,
            }}
            account={account}
            modelConfiguration={modelConfiguration}
            updateControls={updateControls}
            webLink={markdownWebLink}
            onOpenExternalLink={openExternalLink}
          />
        ) : null
      }
    >
      {inboxOpen ? (
        <InboxHandoffProvider
          client={client}
          account={snapshot.inbox.accountScope}
          binding={snapshot.inbox.binding}
          tasks={snapshot.taskIndex}
          workspaces={snapshot.workspaces}
          drafts={handoffDrafts}
          ids={[
            ...(inboxPage.conversation?.messages.flatMap((m) => m.taskIds) ??
              []),
            ...(inboxPage.task ? [inboxPage.task.taskId] : []),
          ]}
          revision={[
            bridgeGeneration,
            snapshot.historyEpoch,
            snapshot.blockVersions.taskIndex,
            inboxPage.task?.detail?.requestId,
          ].join("/")}
          onVerify={verifyDraftAliases}
          onOpen={openLinkedSession}
          onCreate={startHandoffDraft}
          onResume={showHandoffDraft}
        >
          {handoffNotice && <p role="status">{t(handoffNotice)}</p>}
          <InboxMain
            inbox={snapshot.inbox}
            controller={inboxPage}
            onOpenConnectors={() => navigation.openAppPage("mcp")}
          />
        </InboxHandoffProvider>
      ) : route === "skills" ? (
        <SkillsManagement
          pluginNavigation={
            <PluginNavigation
              active="skills"
              onChange={navigation.openAppPage}
            />
          }
          loading={
            <PluginLoadingPage
              active="skills"
              onChange={navigation.openAppPage}
            />
          }
          query={pluginQuery}
          onQuery={setPluginQuery}
          covered={settingsOpen}
          catalogRefresh={skillCatalogRefresh}
          onUseSkill={(asset, catalog) => {
            if (bridgeUnavailable) return "connection_unavailable";
            const draft = newTaskDrafts.getDraft(unscopedNewTaskDraftId);
            const candidate = resolveSlashCandidates({
              input: {
                query: asset.invocationName,
                tail: composerDraftText(draft),
                explicitSkill: true,
              },
              commands: [],
              catalog,
              skillsOnly: true,
            }).find(
              (item) =>
                item.kind === "skill" &&
                item.skillPolicyKey === asset.skillPolicyKey,
            );
            if (!candidate || candidate.kind !== "skill" || !candidate.enabled)
              return "skill_unavailable";
            const next = draftWithSkillCandidate(draft, candidate);
            if (!composerDraftWithinLimits(next)) return "draft_too_large";
            newTaskDrafts.setDraft(unscopedNewTaskDraftId, next);
            navigation.openNewTaskDraft(null);
            return "opened";
          }}
        />
      ) : route === "mcp" ? (
        <McpManagement
          pluginNavigation={
            <PluginNavigation active="mcp" onChange={navigation.openAppPage} />
          }
          loading={
            <PluginLoadingPage active="mcp" onChange={navigation.openAppPage} />
          }
          query={pluginQuery}
          onQuery={setPluginQuery}
        />
      ) : route === "scheduled-tasks" ? (
        <ScheduledTasks />
      ) : (
        <div
          className="workbench-view"
          data-view={newTaskDraftActive ? "new-task" : "task"}
        >
          <TaskWorkspace
            newTask={newTaskDraftActive}
            starterConfig={
              newTaskDraftActive
                ? {
                    disabled: composerLocked,
                    contextBlocked:
                      Boolean(handoff) || currentComposerDraft.kind === "skill",
                    draftScope: composerDraftScope,
                    scheduledTasksAvailable:
                      snapshot.capabilities.scheduledTaskPersistenceHealth !==
                      "unavailable",
                    targetTextareaRef: composer,
                    onApplyPrompt: (prompt) => {
                      const current = composerDraftRef.current;
                      const blocked =
                        composerLocked ||
                        !newTaskDraftActive ||
                        Boolean(handoff) ||
                        current.kind === "skill";
                      if (blocked) {
                        return false;
                      }
                      const next = {
                        ...current,
                        text: prompt,
                      };
                      composerDraftRef.current = next;
                      updateComposerDraft(next);
                      return true;
                    },
                  }
                : undefined
            }
            composer={composerFooter}
            pendingContent={pendingMessages}
            taskContent={
              <TaskContent
                onReport={feedback.open}
                onRunError={feedback.reportRunError}
                key={`${bridgeGeneration}:${snapshot.securityEpoch}:${snapshot.historyEpoch}`}
                task={activeTask}
                renderRunSupplement={renderRunSupplement}
                memory={taskReadingMemory}
                history={{
                  available: Boolean(nextHistoryCursor),
                  loading: historyLoading,
                  onLoad: () => {
                    if (nextHistoryCursor && appState.activeTaskId) {
                      const goal = earlierHistoryGoal(
                        snapshot,
                        appState.activeTaskId,
                        nextHistoryCursor,
                      );
                      if (goal)
                        setHistoryRequests((current) => ({
                          ...current,
                          [goal.taskId]: goal,
                        }));
                    }
                  },
                  onRequest: (runId) => {
                    if (appState.activeTaskId)
                      retainTaskHistory(appState.activeTaskId, runId);
                  },
                  onRelease: releaseTaskHistory,
                }}
                runManifest={
                  snapshot.taskPage?.task.id === appState.activeTaskId
                    ? snapshot.taskPage.runManifest
                    : undefined
                }
                localSubmissions={localReadingInputs}
                webLink={markdownWebLink}
                snapshotReceivedAt={appState.snapshotReceivedAt}
                synchronized={!bridgeUnavailable}
                requestingStop={Boolean(
                  stopRequestPending &&
                  currentStopFeedback?.runId === activeTask?.currentRunId,
                )}
                revision={snapshot.revision}
                composerHasDraft={composerDraftHasContent(composerDraft)}
                retryAvailable={
                  taskDraftAction.allowed && taskDraftAction.prepareRunInput
                }
                responseDisabled={bridgeUnavailable}
                fileChangesEnabled={snapshot.capabilities.typedFileChanges}
                outputsEnabled={snapshot.capabilities.typedOutputs}
                onShowOutputs={taskPanel.showOutputs}
                onCompact={compactTask}
                onInspectDraft={() => composer.current?.focus()}
                onPrepareRetry={prepareRetry}
                onRetryInput={(taskId, operationId) =>
                  void actOnFailedInput(taskId, operationId, false)
                }
                onDiscardInputRetry={(taskId, operationId) =>
                  void actOnFailedInput(taskId, operationId, true)
                }
                onEditInput={editRunInput}
                onOpenSettings={navigation.openSettings}
                onOpenConnectors={() => navigation.openAppPage("mcp")}
                connectorName={connectorName}
                recharge={{
                  available: snapshot.account.state === "authenticated",
                  busy: accountBusy,
                  onOpen: account.openRecharge,
                }}
                onPreviewFile={taskPanel.openFilePreview}
                loadRunTools={loadRunTools}
                securityEpoch={snapshot.securityEpoch}
                workspaceRoot={
                  taskPanel.workspace && !taskPanel.workspace.redacted
                    ? taskPanel.workspace.canonicalRoot || null
                    : null
                }
                workspaceIdentity={
                  taskPanel.workspaceFilesAvailable && taskPanel.workspace
                    ? {
                        workspaceId: taskPanel.workspace.id,
                        workspaceEpoch: taskPanel.workspace.epoch,
                      }
                    : null
                }
                onPreviewWorkspaceFile={
                  taskPanel.workspaceFilesAvailable
                    ? taskPanel.openWorkspaceFile
                    : undefined
                }
                loadFilePreview={loadFilePreview}
                describeFile={describeFile}
                loadAttachmentThumbnail={loadAttachmentThumbnail}
                onOpenSentAttachment={(target, name, opener) => {
                  attachmentViewerOpener.current = opener;
                  setAttachmentViewer({ media: target, name });
                }}
                onReviewFileChanges={taskPanel.openFileChanges}
                onRespond={(payload) =>
                  void approvals.respond(activeTask, payload)
                }
                renderPendingUi={(props) => {
                  const { taskId, ...panelProps } = props;
                  return (
                    <ApprovalPanel
                      {...panelProps}
                      responsePhase={approvals.responsePhase(
                        taskId,
                        props.pending,
                      )}
                    />
                  );
                }}
              />
            }
          />
        </div>
      )}
      <GlobalSearch
        open={searchOpen}
        onClosed={navigation.restoreSearchFocus}
        {...search.dialog}
        onClose={() => navigation.closeSearch("opener")}
      />
      {showQuickModel && (
        <QuickModelDialog
          models={snapshot.models}
          configuration={modelConfiguration}
          returnFocus={composerModelTrigger}
          onClose={() => setQuickModelOwner(null)}
          onManage={manageModels}
        />
      )}
      <ModelSetupDialog
        open={modelSetup.dialogOpen}
        customProvidersAvailable={modelSetup.customProvidersAvailable}
        returnFocus={modelSetup.returnFocus}
        disabled={modelSetup.disabled}
        onClose={modelSetup.finish}
        onLogin={() => runModelSetupAction("login")}
        onConfigure={() => navigation.openSettings("models")}
      />
      <LegacyImportNotice
        control={legacyImport}
        open={
          route === "workbench" &&
          !modelSetup.open &&
          !settingsOpen &&
          !searchOpen &&
          !bridgeUnavailable
        }
      />

      <TaskArchiveNotice
        focusComposer={(taskId) => {
          if (activeTaskIdRef.current !== taskId) return false;
          composer.current?.focus();
          return true;
        }}
      />
      <TaskRenameDialog />
      <TaskDeleteDialog />
      <MediaLightbox
        target={attachmentViewer}
        load={loadAttachmentPreview}
        securityEpoch={snapshot.securityEpoch}
        onClose={() => {
          setAttachmentViewer(null);
          const opener = attachmentViewerOpener.current;
          attachmentViewerOpener.current = null;
          // The draft and its attachments are untouched; focus returns to the
          // chip the viewer was opened from.
          if (opener?.isConnected) opener.focus();
        }}
      />
    </AppShell>
  );
  return (
    <NavigationProvider value={navigation.actions}>
      <TaskListProvider value={taskList}>
        <FileMenuProvider value={fileMenuHandler}>
          {shell}
          {feedbackDialog}
        </FileMenuProvider>
      </TaskListProvider>
    </NavigationProvider>
  );
}
