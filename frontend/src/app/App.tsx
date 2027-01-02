import { WorkbenchNavigationItem } from "./WorkbenchNavigationItem.tsx";
import { PluginNavigation, PluginLoadingPage } from "./PluginNavigation.tsx";
import { localReadingAnchor } from "../features/tasks/assistant-output.ts";
import {
  conversationFileReferable,
  conversationFiles,
  messageFiles,
} from "./conversation-files.ts";
import { notificationTextRegistration } from "../features/tasks/notification-text.ts";
import {
  FileMenuProvider,
  type FileMenuHandler,
} from "../components/FileMenu.tsx";
import { performFileMenuAction } from "../features/tasks/reply-files.ts";
import type { MarkdownWebLink } from "../components/ai/Markdown.tsx";
import { Message } from "../components/ai/Message.tsx";
import { InboxHandoffProvider } from "../features/inbox/InboxHandoff.tsx";
import type { HandoffDraft } from "../stores/handoff-drafts.ts";
import { useHostDrafts } from "./host-drafts.ts";
import {
  useCallback,
  useEffect,
  useMemo,
  useReducer,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { AppShell } from "./AppShell.tsx";
import {
  documentHasAttention,
  subscribeDocumentAttention,
} from "./document-attention.ts";
import { conversationCovered } from "./conversation-cover.ts";
import { useCompletionReceipt } from "../features/tasks/hooks/completion-receipt.ts";
import {
  TaskListProvider,
  useTaskList,
} from "../features/tasks/hooks/task-list.ts";
import { useSharedActions } from "../features/tasks/hooks/shared-actions.ts";
import { useSharedWatch } from "../features/tasks/hooks/shared-watch.ts";
import {
  sharedPlaceholder,
  sharedProductMessage,
  sharedSendHeld,
} from "../features/tasks/shared-task.ts";
import { TaskArchiveNotice } from "../features/tasks/TaskArchiveNotice.tsx";
import { TaskDeleteDialog } from "../features/tasks/TaskDeleteDialog.tsx";
import { TaskHistoryRecovery } from "../features/tasks/TaskHistoryRecovery.tsx";
import { TaskProjectFeedback } from "../features/tasks/TaskProjectFeedback.tsx";
import { TaskRenameDialog } from "../features/tasks/TaskRenameDialog.tsx";
import {
  announceFeedback,
  attentionStatus,
  clearSecurityFeedback,
  dismissFeedback,
  observeFeedback,
  resetFeedback,
  type ShellStatus,
} from "../stores/feedback-state.ts";
import { feedbackStore } from "../stores/feedback.ts";
import { feedbackWriter } from "../stores/feedback-writer.ts";
import { useStore } from "../stores/react/use-store.ts";
import {
  connectionFailurePresentation,
  connectionStatus,
} from "./connection-status.ts";
import {
  ConnectionNotice,
  nextConnectionOutage,
  useConnectionNotice,
  type ConnectionOutage,
} from "./ConnectionNotice.tsx";
import { useConnectorNames } from "../components/connector-tool-name.ts";
import { Icon } from "../components/ui/Icon.tsx";
import { DiagnosticDisclosure } from "../components/ui/DiagnosticDisclosure.tsx";
import { Button } from "../components/ui/button.tsx";
import { Tooltip } from "../components/ui/tooltip.tsx";
import { useEventCallback } from "../components/ui/useEventCallback.ts";
import { AccountAvatar } from "../features/account/AccountAvatar.tsx";
import { AccountIdentity } from "../features/account/AccountIdentity.tsx";
import { ConnectionFailureScreen } from "../features/connection/ConnectionFailureScreen.tsx";
import { useFeedbackReports } from "../features/feedback/FeedbackReports.tsx";
import { useAccountCommands, useUpdates } from "../features/account/hooks.ts";
import { officialWebsite } from "../features/account/product-identity.ts";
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
import {
  McpRunInstallations,
  mcpAtRun,
} from "../features/mcp/McpRunInstallations.tsx";
import { OfficeRunRequest } from "../features/office/OfficeRequestCard.tsx";
import { StartedTasks } from "../features/tasks/SeparateTasks.tsx";
import { AddProjectNotice } from "../features/workspaces/AddProjectNotice.tsx";
import { ProjectHeading } from "../features/workspaces/ProjectHeading.tsx";
import { TaskWorkspaceDirectory } from "../features/workspaces/TaskWorkspaceDirectory.tsx";
import { useWorkspaceChoices } from "../features/workspaces/hooks.ts";
import { Knowledge } from "../features/knowledge/Knowledge.tsx";
import { ScheduledTasks } from "../features/scheduled-tasks/ScheduledTasks.tsx";
import { TaskInformation } from "../features/tasks/TaskInformation.tsx";
import { RunOutputs } from "../features/tasks/RunOutputs.tsx";
import {
  allFiles,
  EmptyOutputBrowser,
  OutputSearch,
  type OutputFilter,
} from "../features/tasks/OutputFilters.tsx";
import { useTaskPanel } from "../features/task-panel/hooks.ts";
import { TaskSidePanel } from "../features/task-panel/TaskSidePanel.tsx";
import { webPageAddress } from "../features/task-panel/web-page-address.ts";
import {
  MediaLightbox,
  type MediaViewerTarget,
} from "../components/MediaLightbox.tsx";
import { TaskList } from "../features/tasks/TaskList.tsx";
import { TaskWorkspace } from "../features/tasks/NewTaskView.tsx";
import { taskProblemRequest } from "../features/tasks/TaskContent.tsx";
import { TaskConversation } from "../features/tasks/TaskConversation.tsx";
import { LocalSubmissionMessage } from "../features/tasks/LocalSubmissionMessage.tsx";
import { useTaskRun } from "../features/tasks/hooks/task-run.ts";
import { useComposerDrafts } from "../features/composer/hooks/drafts.ts";
import { useComposer } from "../features/composer/hooks/composer.ts";
import { isQueuedMessage } from "../features/composer/message-queue.ts";
import { TakeBackActions } from "../features/composer/MessageQueue.tsx";
import { TaskComposer } from "../features/composer/TaskComposer.tsx";
import { composerDraftHasContent } from "../features/composer/slash.ts";
import {
  useHostClient,
  useHostConnection,
  useHostSession,
} from "../services/react/host.tsx";
import {
  useHostCommandPending,
  useHostCommandsPending,
} from "../services/react/host-command.ts";
import { reportRendererError } from "../services/renderer-errors.ts";
import { desktopPlatform } from "../platform/keyboard.ts";
import { snapshotStore } from "../stores/snapshot.ts";
import { snapshotWriter } from "../stores/snapshot-writer.ts";
import { AppProvider } from "./provider.tsx";
import { useI18n } from "../i18n/context.ts";
import { selectActiveTask, orderedProjects } from "../stores/selectors.ts";
import { initialAppState, appReducer } from "../stores/store.ts";
import { navigableTasks } from "../stores/task-visibility.ts";
import { navigationStore } from "../stores/navigation.ts";
import { NavigationProvider } from "../stores/react/navigation.ts";
import { useNavigation } from "./navigation.ts";
import { type ModelSetupAction } from "../stores/model-setup.ts";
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
import {
  ConfigRecoveryNotice,
  useConfigRecovery,
} from "../features/config-recovery/ConfigRecoveryNotice.tsx";
export default function App() {
  return (
    <AppProvider>
      <AppContent />
    </AppProvider>
  );
}

/**
 * Pages still being tried out: only `npm run dev` shows them. No build does,
 * nor do the tests, which load the interface as a server would.
 */
const developmentPages =
  import.meta.env.DEV && !import.meta.env.SSR
    ? ([["knowledge", "knowledge.title", "book"]] as const)
    : [];

function AppContent() {
  const { locale, t } = useI18n();
  const [appState, dispatchApp] = useReducer(appReducer, initialAppState);
  // Where the person is (stores/navigation.ts). The navigation below writes
  // it, never while rendering.
  const {
    place: { route, settingsOpen, searchOpen },
    settingsFocus,
    notificationTaskMissing,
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
  // The account's operations and their feedback; other features observe
  // them in flight through the shared keys.
  const account = useAccountCommands(feedbackWriter);
  const accountBusy = useHostCommandPending("account");
  const accountCancelBusy = useHostCommandPending("account.cancel");
  // A directory choice or Add project in flight holds the new task's draft:
  // it can be neither sent nor moved to another directory or model.
  const workspaceChoosing = useHostCommandPending("workspace.choose");
  const workspaceChoices = useWorkspaceChoices();
  const updates = useUpdates();
  const hostConnection = useHostConnection();
  // The model configuration commands: user-added models, the catalog
  // refresh, the reset. The models feature runs them under the shared key
  // `models.configuration`, which the Settings page observes.
  const modelConfiguration = useModelConfiguration(
    feedbackWriter,
    hostConnection.generation,
  );
  const [attachmentViewer, setAttachmentViewer] = useState<MediaViewerTarget<
    import("../contracts/contracts.ts").MediaTarget
  > | null>(null);
  const attachmentViewerOpener = useRef<HTMLButtonElement | null>(null);
  // A Task's operations hold `task:<id>`, one at a time
  // whichever feature starts them: the Task list's rename, archive and
  // delete, the Task's model choice (the Composer's) and its compaction (the
  // Run's). Each holds it through the committed view it waits for.
  const taskOperationPending = useHostCommandsPending();
  const reasoningEffort = useReasoningEffort();
  const {
    generation: bridgeGeneration,
    ready: bridgeReady,
    viewSyncFailed,
    taskFailure,
    unavailable: bridgeUnavailable,
    retrying: connectionBusy,
    retry: retryViewSynchronization,
  } = useHostSession();
  // The Tasks' approvals: the mode change and the answer to a permission
  // request. Called after useAccountCommands: the snapshot store calls
  // their listeners in that order, the order of the acceptance hub.
  const approvals = useApprovals(feedbackWriter, hostConnection.generation);
  const [rootRenderBlockReason, setRootRenderBlockReason] = useState<
    "bootstrap_failed" | null
  >(null);
  // A trusted view's lost sync, and the notice it calls for once it lasts.
  const [connectionOutage, setConnectionOutage] =
    useState<ConnectionOutage>(null);
  const connectionNoticeKind = useConnectionNotice(connectionOutage);
  const client = useHostClient();
  const hostSettings = useHostSettings(client, bridgeReady, bridgeGeneration);
  const configRecovery = useConfigRecovery(
    client,
    bridgeReady,
    bridgeGeneration,
  );
  const draftStore = useHostDrafts(client, bridgeReady, bridgeGeneration);
  // Transition T4: old credentials the identity migration left for the user.
  const legacyImport = useLegacyImport(client, bridgeReady, bridgeGeneration);
  // The feedback store's writes, under the names the call sites here use
  // until their features take them over.
  const { update: updateFeedbackState } = feedbackWriter;
  // The connection's notice is read out once, as it comes into view.
  useEffect(() => {
    if (!connectionNoticeKind) return;
    updateFeedbackState((current) =>
      announceFeedback(
        current,
        attentionStatus(
          connectionNoticeKind === "reopen"
            ? "connection.notice.reopen"
            : "connection.notice.sync_failed",
          { scope: "connection" },
        ),
      ),
    );
  }, [connectionNoticeKind, updateFeedbackState]);
  function resetFeedbackContext() {
    composerState.submission.startGeneration();
    taskList.startGeneration();
    updateFeedbackState(resetFeedback);
  }
  function invalidateFeedbackSecurity() {
    composerState.submission.securityInvalidated();
    updateFeedbackState(clearSecurityFeedback);
  }
  const snapshot = appState.snapshot;
  const updateHostSettings = hostSettings.update;
  const recordAutomaticErrorReports = useCallback(
    (enabled: boolean) =>
      updateHostSettings({ automaticErrorReports: enabled }),
    [updateHostSettings],
  );
  const shareNewTasks = useCallback(
    (share: boolean) => updateHostSettings({ shareNewTasks: share }),
    [updateHostSettings],
  );
  const connectorNames = useConnectorNames(snapshot.mcpConnectors);
  const { controls: feedback, dialog: feedbackDialog } = useFeedbackReports(
    client,
    bridgeReady,
    snapshot.taskIndex,
    {
      enabled: hostSettings.settings?.automaticErrorReports ?? null,
      record: recordAutomaticErrorReports,
    },
    connectorNames,
  );
  const installation = snapshot.mcpInstallation;
  const secretMaxBytes = snapshot.capabilities.mcpSecretMaxBytes;
  // The Office card is the page's Task's, the only Task whose Runs show.
  const officeComponent = snapshot.officeComponent;
  const officeRequest = snapshot.taskPage?.officeRequest ?? null;
  const startedTasks = useMemo(
    () =>
      snapshot.taskIndex.filter(
        (task) => task.startedBy?.taskId === appState.activeTaskId,
      ),
    [snapshot.taskIndex, appState.activeTaskId],
  );
  const renderRunSupplement = useMemo(
    () =>
      installation.operations.length ||
      installation.notice ||
      officeRequest ||
      startedTasks.length
        ? ({
            taskId,
            runId,
            disabled,
          }: {
            taskId: string;
            runId: string;
            disabled: boolean;
          }) => {
            const mcp = mcpAtRun(installation, taskId, runId);
            const started = startedTasks.filter(
              ({ startedBy }) =>
                startedBy?.taskId === taskId && startedBy.runId === runId,
            );
            // Nothing for this Run: its reply keeps the status bar inside.
            if (
              !mcp.operations.length &&
              !mcp.notice &&
              !started.length &&
              officeRequest?.runId !== runId
            )
              return null;
            return (
              <>
                <McpRunInstallations
                  installation={installation}
                  taskId={taskId}
                  runId={runId}
                  disabled={disabled}
                  secretMaxBytes={secretMaxBytes}
                />
                <OfficeRunRequest
                  component={officeComponent}
                  request={officeRequest}
                  taskId={taskId}
                  runId={runId}
                  disabled={disabled}
                />
                <StartedTasks tasks={started} synchronized={!disabled} />
              </>
            );
          }
        : undefined,
    [
      installation,
      secretMaxBytes,
      officeComponent,
      officeRequest,
      startedTasks,
    ],
  );

  const snapshotLoaded = appState.snapshotReceivedAt !== null;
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
  const failedTask =
    taskFailure?.taskId === appState.activeTaskId ? taskFailure : null;
  const activeTask = useMemo(
    () => (failedTask ? null : selectActiveTask(appState)),
    [appState, failedTask],
  );
  // The shown Task's Run (features/tasks): its history pages and reading
  // positions, the reads of its process and files, and its commands.
  const run = useTaskRun({
    snapshot,
    activeTask,
    activeTaskId: appState.activeTaskId,
    snapshotLoaded,
    feedback: feedbackWriter,
  });
  const selectedTaskSummary = snapshot.taskIndex.find(
    (task) => task.id === appState.activeTaskId,
  );
  const activeTaskIdRef = useRef<string | null>(null);
  activeTaskIdRef.current = appState.activeTaskId;
  // The Task panel beside the shown Task (features/task-panel): its tabs,
  // the previews, the review of a Run's changes, the outputs and the
  // workspace file tree.
  const taskPanel = useTaskPanel({
    snapshot,
    activeTask,
    activeTaskId: appState.activeTaskId,
  });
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
  const newTaskDraftActive =
    appState.draftOpen || appState.activeTaskId === null;
  const showingNewTaskDraft = route === "workbench" && newTaskDraftActive;
  // The Composer's drafts (features/composer): which one shows, an inbox
  // handoff's included, the scope its actions belong to, and its directory.
  const composerDrafts = useComposerDrafts({
    draftStore,
    snapshot,
    activeTask,
    activeTaskId: appState.activeTaskId,
    selectedTaskSummary,
    newTaskDraftActive,
    draftProjectId: appState.draftProjectId,
  });
  const {
    composerDraft,
    composerDraftScope,
    composerWorkspace,
    personalComposerCatalog,
  } = composerDrafts;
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
  // A web link of the conversation opens beside it; with Ctrl (Command on
  // macOS), and for mail, it goes to the system browser like any other.
  const openWebPage = useEventCallback(taskPanel.openWebPage);
  const conversationWebLink = useMemo<MarkdownWebLink>(
    () => ({
      failedLabel: t("link.open_failed"),
      onOpen: (href, event) => {
        const system =
          desktopPlatform() === "macos" ? event.metaKey : event.ctrlKey;
        const address = system ? null : webPageAddress(href);
        return address && openWebPage(address, event.currentTarget)
          ? Promise.resolve(true)
          : openExternalLink(href);
      },
    }),
    [openExternalLink, openWebPage, t],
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
  const sharedActions = useSharedActions();
  useSharedWatch({
    task: newTaskDraftActive || route !== "workbench" ? null : activeTask,
    tasks: snapshot.taskIndex,
  });
  const appMutationDisabled = bridgeUnavailable;
  const taskMutationPending =
    (activeTask !== null && taskOperationPending(`task:${activeTask.id}`)) ||
    approvals.taskMutationPending(activeTask);
  const taskMutationDisabled =
    appMutationDisabled || taskMutationPending || !!failedTask;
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
  // The Composer (features/composer): the next message, its model and
  // approval mode, its files and commands, its submission and stop, and the
  // inbox handoff in the new task's draft.
  const composerState = useComposer({
    snapshot,
    activeTask,
    activeTaskId: appState.activeTaskId,
    selectedTaskSummary,
    newTaskDraftActive,
    drafts: composerDrafts,
    skillCatalog: composerSkills.catalog,
    taskMutationDisabled,
    generationNow: hostConnection.generation,
    feedback: feedbackWriter,
    workspaceChoices,
    conversationFileReferable,
    messageFiles,
    // Navigation's and the Run's own, below; called only once this render
    // is done.
    slash: {
      newTask: () => navigation.beginNewTask(),
      compact: () => void run.compact(),
    },
    openNewTaskDraft: () => navigation.openNewTaskDraft(null),
    navigation: {
      selectTaskWhenListed: (taskId) => navigation.selectTaskWhenListed(taskId),
      taskPending: (taskId) => navigation.taskPending(taskId),
      showWorkbench: () => navigation.showPage("workbench"),
    },
    readingAnchor: localReadingAnchor,
    retainHistory: run.retainHistory,
    noteSentInput: run.noteSentInput,
  });
  const {
    setNewTaskApprovalOverride,
    newTaskRequestedModel,
    newTaskApprovalMode,
    composer,
    composerModelTrigger,
    inputHistoryReader,
    taskDraftAction,
    attachmentOperation,
    loadAttachmentPreview,
    pruneDrafts,
    currentComposerDraft,
    newTaskModelState,
    fileReferenceAllowed,
    quotesAvailable,
    addQuotes,
    prepareFileReferenceRef,
    composerLocked,
    applyStarterPrompt,
    startWithSkill,
    startWithPrompt,
  } = composerState;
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
  // The Settings section shown, while Settings is open.
  const [settingsSection, setSettingsSection] = useState<string | null>(null);
  feedbackWriter.setContext({
    taskId: newTaskDraftActive ? null : (activeTask?.id ?? null),
    scope: composerDraftScope,
    route,
    settingsOpen,
    settingsSection: settingsOpen ? settingsSection : null,
    // The connection's notice takes the sign-in notice's place.
    signInBanner: modelSetup.signInBanner !== null && !connectionNoticeKind,
  });
  // Where the person goes, and what that settles (app/navigation.ts).
  const navigation = useNavigation({
    snapshot,
    activeTaskId: appState.activeTaskId,
    dispatch: dispatchApp,
    composer,
    modelSetup,
    renaming: taskList.rename.editor !== null,
    newTaskProjectId: initialNewTaskProjectId,
    leaveHandoff: composerState.leaveHandoff,
    prepareNewTaskDraft: composerState.prepareNewTaskDraft,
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
    !failedTask &&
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
  // Whether anything the App holds is over the shown Task's conversation
  // (app/conversation-cover.ts): the Run opens nothing unasked under it.
  const conversationCover = conversationCovered({
    place: { route, settingsOpen, searchOpen },
    stageExposed: taskStageExposed,
    dialogs: {
      rename: taskList.rename.editor !== null,
      deletion: taskList.deletion.open,
      feedback: feedbackDialog !== null,
      quickModel: showQuickModel,
      mediaViewer: attachmentViewer !== null,
    },
  });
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
  // Subscribe before connection bootstrap, including a queued native click.
  useEffect(() => {
    if (!client.available()) return;
    return client.onTaskOpen(navigation.taskOpenRequested, (error) => {
      // An event the Renderer cannot read is a fault of its own.
      reportRendererError("error", error);
      navigation.notificationTaskMissing();
    });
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
        run.observeSnapshot(previous, next);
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
        composerState.submission.acceptSnapshot(next, generation);
        run.acceptSnapshot(next);
        composerState.acceptListed(next);
        dispatchApp({
          type: "snapshot.accepted",
          snapshot: next,
          receivedAt: performance.now(),
          generation,
        });
        // The Task waiting to open opens if this snapshot lists it, after
        // the reducer took the snapshot; the draft kept for it moves first.
        navigation.openListedTask(next, composerState.submission.takeDraftFor);
      },
      onStatus: (next) => {
        const bootstrap =
          next.kind !== "connected" &&
          next.kind !== "recovering" &&
          next.failure === "bootstrap_failed";
        if (next.kind === "connected") setRootRenderBlockReason(null);
        else if (bootstrap) setRootRenderBlockReason("bootstrap_failed");
        setConnectionOutage((previous) =>
          nextConnectionOutage(previous, next, Date.now()),
        );
        const status = connectionStatus(next);
        // An outage's failures are read out as its notice comes into view,
        // not as each attempt fails.
        updateFeedbackState((current) =>
          observeFeedback(
            current,
            "connection",
            "condition",
            next.kind === "connected" ? null : status,
            bootstrap,
          ),
        );
      },
      onSecurityInvalidated: (securityEpoch, generation) => {
        inputHistoryReader.clear();
        invalidateFeedbackSecurity();
        snapshotWriter.clear();
        run.securityInvalidated();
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
        run.startGeneration();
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
  }, [hostConnection, approvals.startGeneration, pruneDrafts]);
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
        beforeRunId: route === "workbench" ? run.history.cursor : null,
        runLimit: 4,
        management,
        search: searchOpen,
        searchQuery: searchOpen ? search.hostQuery : "",
        searchCursor: searchOpen ? search.cursor : null,
        receipts: composerState.submission.receipts,
      })
      .catch(() => undefined);
  }, [
    hostConnection,
    route,
    appState.activeTaskId,
    bridgeGeneration,
    searchOpen,
    composerState.submission.receipts,
    run.history.cursor,
    search.hostQuery,
    search.cursor,
  ]);
  // The native shortcuts (app/navigation.ts).
  useEffect(() => {
    if (!client.available()) return;
    return client.onShortcut((detail) => navigation.shortcut(detail.id));
  }, [client, navigation.shortcut]);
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
  // Shows an inbox handoff's draft in the workbench: the Composer takes it,
  // and the inbox's Task closes, in one render.
  function showHandoffDraft(draft: HandoffDraft) {
    navigation.forgetPendingTask();
    composerState.handoff.show(draft);
    inboxPage.closeTask();
    dispatchApp({ type: "task.draft.opened", projectId: null });
    navigation.showPage("workbench");
  }
  function openLinkedSession(id: string) {
    inboxPage.closeTask();
    navigation.openTask(id);
  }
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
  const activeTaskTitle = activeTask
    ? activeTask.title || t("task.item", { id: activeTask.id })
    : selectedTaskSummary?.title ||
      t(newTaskDraftActive ? "task.new" : "task.open");
  // The connection's notice, where the person works: by the input on the
  // workbench, at the top of a page without one (and of Settings).
  const connectionNotice = (placement: "composer" | "page") =>
    connectionNoticeKind && (
      <ConnectionNotice
        kind={connectionNoticeKind}
        busy={connectionBusy}
        placement={placement}
        onRetry={() => void retryViewSynchronization()}
        returnFocus={() =>
          placement === "composer"
            ? composer.current?.focus()
            : searchButton.current?.focus()
        }
      />
    );
  // The Composer's messages the Host does not show yet, in the Run's view
  // (features/tasks).
  const localReadingInputs = composerState.submission.visible.map((entry) => ({
    operationId: entry.operationId,
    anchor: entry.anchor,
    content: (
      <LocalSubmissionMessage
        key={entry.operationId}
        entry={entry}
        tasks={snapshot.taskIndex}
        onResend={
          composerState.submission.canResend(entry)
            ? () => void composerState.submission.resend(entry)
            : undefined
        }
        resendDisabled={sharedSendHeld(entry.taskId, activeTask)}
        onDelete={() => composerState.submission.remove(entry)}
      />
    ),
  }));
  // A message sent for a new Task is that Task's conversation already.
  const newTaskPage = newTaskDraftActive && localReadingInputs.length === 0;
  const currentStopFeedback = composerState.submission.stopFeedback;
  const taskOperationFeedback = Object.values(statuses.entries).filter(
    (entry) =>
      entry &&
      !entry.key.startsWith("task:project:") &&
      // A Metask page a Run's card asked for answers on that card.
      !entry.key.startsWith("account:page:run:") &&
      entry.audience.scope === "task" &&
      entry.audience.taskId === activeTask?.id,
  );
  const composerCatalogFeedback =
    statuses.entries[`composer-catalog:${composerDraftScope}`];
  // The Run of the shown Task whose card asked for a Metask page that did
  // not open, the latest one if several did (features/account).
  const pageFailedRunId =
    Object.values(statuses.entries)
      .filter(
        (entry) =>
          entry?.tone === "attention" &&
          entry.key.startsWith("account:page:run:") &&
          entry.audience.scope === "task" &&
          entry.audience.taskId === activeTask?.id,
      )
      .sort((left, right) => (right?.cycle ?? 0) - (left?.cycle ?? 0))[0]
      ?.key.slice("account:page:run:".length) ?? null;
  // The Composer as the workbench shows it (features/composer), with what
  // other features give it.
  const composerFooter = (
    <TaskComposer
      composer={composerState}
      drafts={composerDrafts}
      task={activeTask}
      snapshot={snapshot}
      newTaskDraftActive={newTaskDraftActive}
      sharedInputPlaceholder={(task) => {
        const id =
          task?.sharing && sharedPlaceholder(task.sharing, documentAttention);
        return task?.sharing && id
          ? t(id, { product: t(sharedProductMessage[task.sharing.product]) })
          : undefined;
      }}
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
      modelSetup={{
        unconfigured: modelSetup.notice?.action === "start",
        title: modelSetup.notice
          ? t(modelSetupMessage(modelSetup.notice))
          : undefined,
      }}
      modelNotice={
        <ModelSetupNotices setup={modelSetup} onAction={runModelSetupAction} />
      }
      connectionNotice={connectionNotice("composer")}
      modelMenuActions={
        modelOwner
          ? {
              add: () => setQuickModelOwner(modelOwner),
              manage: manageModels,
            }
          : undefined
      }
      membership={{
        disabled: bridgeUnavailable || accountBusy,
        open: () => account.openMembership(),
      }}
      skillReadFailure={<SkillReadFailure scope={composerSkills} />}
      reasoningEffort={reasoningEffort}
      conversationFiles={filesInConversation}
      earlierFiles={{
        load: run.history.loadEarlierFiles,
        loading: run.history.loading,
      }}
      snapshotReceivedAt={appState.snapshotReceivedAt}
      onRecoverRun={(taskId, runId, text) =>
        text === null
          ? run.retryRun(taskId, runId)
          : run.continueRun(taskId, runId, text)
      }
      onRetrySessionClose={run.retrySessionClose}
      onRetryModelsCatalog={() => runModelSetupAction("refresh")}
      onOpenAttachment={(attachment, opener) => {
        attachmentViewerOpener.current = opener;
        setAttachmentViewer({
          media: { kind: "draftAttachment", token: attachment.token },
          name: attachment.displayName,
        });
      }}
      onDismissFeedback={(key, cycle) =>
        updateFeedbackState((current) => dismissFeedback(current, key, cycle))
      }
    />
  );
  const panelTask = taskPanel.task;
  const panelTab = taskPanel.target.activeTab;
  const outputTab = panelTab?.kind === "outputs" ? panelTab : null;
  // An absent projection is not evidence of an empty conversation.
  const showEmptyOutputs =
    snapshot.capabilities.typedOutputs &&
    (!panelTab || outputTab) &&
    (panelTask
      ? panelTask.conversationOutputs?.length === 0
      : showingNewTaskDraft);
  const outputKey = JSON.stringify([panelTask?.id, snapshot.securityEpoch]);
  // With no object open, the panel shows the list when there is one.
  const outputList =
    panelTask &&
    (outputTab || (!panelTab && panelTask.conversationOutputs?.length))
      ? (panelTask.conversationOutputs ?? [])
      : null;
  const outputFilter = outputTab
    ? (taskPanel.views.stateFor(outputTab.tabId).outputFilter ?? allFiles)
    : undefined;
  const setOutputFilter = outputTab
    ? (value: OutputFilter) =>
        taskPanel.views.setOutputFilter(outputTab.tabId, value)
    : undefined;
  const listSearch =
    outputFilter &&
    setOutputFilter &&
    taskPanel.target.session.tabs.length === 1 &&
    panelTask?.conversationOutputs?.length ? (
      <OutputSearch value={outputFilter} onChange={setOutputFilter} />
    ) : null;
  const shell = (
    <AppShell
      taskTitle={
        settingsOpen
          ? t("settings.title")
          : route === "knowledge"
            ? t("knowledge.title")
            : route === "skills"
              ? t("plugins.title")
              : route === "mcp"
                ? t("plugins.title")
                : route === "scheduled-tasks"
                  ? t("scheduled.title")
                  : activeTaskTitle
      }
      contextVisible={
        !settingsOpen &&
        route === "workbench" &&
        // A message sent for a new Task reads under it before its Task does.
        (activeTask !== null || localReadingInputs.length > 0)
      }
      titlebarActions={
        !settingsOpen && route === "workbench" ? (
          <>
            {activeTask && (
              <button
                type="button"
                className="icon-button focus-ring"
                aria-label={t("report.report_problem")}
                title={t("report.report_problem")}
                disabled={bridgeUnavailable}
                onClick={() =>
                  feedback.open(
                    taskProblemRequest(activeTask, t, connectorNames),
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
      announcement={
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
      revealTaskList={notificationTaskMissing}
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
                ...developmentPages,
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
            updates={updates}
            onOpenWebsite={() =>
              void openExternalLink(officialWebsite).catch(() => false)
            }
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
        route === "knowledge" ||
        route === "skills" ||
        route === "mcp" ||
        route === "scheduled-tasks"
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
                      <ConfigRecoveryNotice
                        control={configRecovery}
                        automaticWorkspaceRoot={
                          snapshot.automaticWorkspaceRoot.canonicalRoot
                        }
                      />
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
                        onRetryShared={sharedActions.retry}
                        renderProjectFeedback={(task) => (
                          <TaskProjectFeedback task={task} />
                        )}
                        onAddProject={() => void workspaceChoices.addProject()}
                        // Add project and the draft's directory choice take
                        // turns under `workspace.choose`: while one is in
                        // flight, the button would do nothing.
                        addProjectDisabled={workspaceChoosing}
                        addProjectNotice={<AddProjectNotice />}
                        notice={
                          notificationTaskMissing !== null ? (
                            <div className="task-list-notice">
                              <p>{t("tasks.notification_task_missing")}</p>
                              <button
                                type="button"
                                className="icon-button focus-ring"
                                aria-label={t("feedback.dismiss")}
                                title={t("feedback.dismiss")}
                                onClick={
                                  navigation.dismissNotificationTaskMissing
                                }
                              >
                                <Icon name="close" />
                              </button>
                            </div>
                          ) : undefined
                        }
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
      rightPanelOpen={
        taskPanel.open &&
        !settingsOpen &&
        !inboxOpen &&
        route !== "knowledge" &&
        !failedTask
      }
      rightPanelToggleRef={taskPanel.toggleRef}
      onTaskStageExposureChange={setTaskStageExposed}
      onToggleRightPanel={route === "knowledge" ? undefined : taskPanel.toggle}
      onDismissRightPanel={taskPanel.dismiss}
      rightPanel={
        !settingsOpen && !inboxOpen && route !== "knowledge" && !failedTask ? (
          <TaskSidePanel
            panel={taskPanel}
            webLink={markdownWebLink}
            onOpenInBrowser={openExternalLink}
            listSearch={listSearch}
            outputs={
              showEmptyOutputs ? (
                <EmptyOutputBrowser key={outputKey} />
              ) : panelTask && outputList ? (
                <RunOutputs
                  key={outputKey}
                  outputs={outputList}
                  loadPreview={run.loadFilePreview}
                  loadThumbnail={run.loadFileThumbnail}
                  taskId={panelTask.id}
                  disabled={bridgeUnavailable}
                  onPreview={
                    taskPanel.workspaceFilesAvailable
                      ? taskPanel.openWorkspaceFile
                      : undefined
                  }
                  onViewSource={
                    taskPanel.workspaceFilesAvailable
                      ? taskPanel.openOutputSource
                      : undefined
                  }
                  describe={run.describeFile}
                  filter={outputFilter}
                  onFilterChange={setOutputFilter}
                  searchInHeader={!!listSearch}
                />
              ) : null
            }
          />
        ) : null
      }
      overlay={
        settingsOpen ? (
          <PageWithNotice notice={connectionNotice("page")}>
            <Settings
              snapshot={snapshot}
              focusTarget={settingsFocus}
              onSectionChange={setSettingsSection}
              onBack={navigation.closeSettings}
              settingsReadFailed={hostSettings.settings?.available === false}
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
              onShareNewTasks={shareNewTasks}
              account={account}
              modelConfiguration={modelConfiguration}
              updates={updates}
              webLink={markdownWebLink}
              onOpenExternalLink={openExternalLink}
            />
          </PageWithNotice>
        ) : null
      }
    >
      {(inboxOpen || route !== "workbench" || failedTask) &&
        connectionNotice("page")}
      {inboxOpen ? (
        <InboxHandoffProvider
          client={client}
          account={snapshot.inbox.accountScope}
          binding={snapshot.inbox.binding}
          tasks={snapshot.taskIndex}
          workspaces={snapshot.workspaces}
          drafts={composerState.handoff.drafts}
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
          onVerify={composerState.handoff.verifyAliases}
          onOpen={openLinkedSession}
          onCreate={(source, storeId, task, message) =>
            composerState.handoff.start(
              source,
              storeId,
              task,
              message,
              showHandoffDraft,
            )
          }
          onResume={showHandoffDraft}
        >
          {composerState.handoff.notice && (
            <p role="status">{t(composerState.handoff.notice)}</p>
          )}
          <InboxMain
            inbox={snapshot.inbox}
            controller={inboxPage}
            onOpenConnectors={() => navigation.openAppPage("mcp")}
          />
        </InboxHandoffProvider>
      ) : route === "knowledge" ? (
        <Knowledge
          key={snapshot.account.accountId}
          account={snapshot.account}
          onLogin={account.beginLogin}
          onUse={(name) => void startWithPrompt(t("knowledge.ask", { name }))}
        />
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
          onUseSkill={startWithSkill}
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
      ) : failedTask ? (
        <div className="workbench-view task-load-failure" role="alert">
          <span>{t("task.load_failed")}</span>
          <button
            type="button"
            className="text-button focus-ring"
            disabled={bridgeUnavailable || failedTask.phase !== "failed"}
            onClick={() => hostConnection.retryTask(failedTask.taskId)}
          >
            {t("task.retry_load")}
          </button>
        </div>
      ) : (
        <div
          className="workbench-view"
          data-view={newTaskPage ? "new-task" : "task"}
        >
          <TaskWorkspace
            newTask={newTaskPage}
            starterConfig={
              newTaskPage
                ? {
                    disabled: composerLocked,
                    contextBlocked:
                      Boolean(composerState.handoff.current) ||
                      currentComposerDraft.kind === "skill",
                    draftScope: composerDraftScope,
                    scheduledTasksAvailable:
                      snapshot.capabilities.scheduledTaskPersistenceHealth !==
                      "unavailable",
                    targetTextareaRef: composer,
                    onApplyPrompt: applyStarterPrompt,
                  }
                : undefined
            }
            composer={composerFooter}
            taskContent={
              <TaskConversation
                run={run}
                task={newTaskDraftActive ? null : activeTask}
                snapshot={snapshot}
                activeTaskId={appState.activeTaskId}
                covered={conversationCover}
                composer={composer}
                onReport={feedback.open}
                onRunError={feedback.reportRunError}
                renderRunSupplement={renderRunSupplement}
                connectorNames={connectorNames}
                localSubmissions={localReadingInputs}
                webLink={conversationWebLink}
                snapshotReceivedAt={appState.snapshotReceivedAt}
                requestingStop={composerState.submission.requestingStop}
                onCancelTurnStart={(operationId) =>
                  void composerState.returnTurnStart(operationId)
                }
                onShowOutputs={taskPanel.showOutputs}
                onInspectDraft={() => composer.current?.focus()}
                quotesAvailable={quotesAvailable}
                onAddQuotes={addQuotes}
                metaskPages={{
                  available: snapshot.account.state === "authenticated",
                  busy: accountBusy,
                  onOpen: (page, runId) => {
                    if (!activeTask) return;
                    const origin = { taskId: activeTask.id, runId };
                    if (page === "recharge") account.openRecharge(origin);
                    else account.openMembership(origin);
                  },
                  failedRunId: pageFailedRunId,
                }}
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
                onOpenSentAttachment={(target, name, opener) => {
                  attachmentViewerOpener.current = opener;
                  setAttachmentViewer({ media: target, name });
                }}
                onReviewFileChanges={taskPanel.openFileChanges}
                onRespond={(payload) =>
                  void approvals.respond(activeTask, payload)
                }
                renderWaitingActions={(input) =>
                  activeTask && isQueuedMessage(input) ? (
                    <TakeBackActions
                      message={input}
                      draft={currentComposerDraft}
                      draftOf={composerState.queuedMessageDraft}
                      onAction={(action) =>
                        void composerState.queueAction(
                          activeTask,
                          input,
                          action,
                        )
                      }
                    />
                  ) : null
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
          <AccountAvatar
            account={snapshot.account}
            generation={
              bridgeReady && !bridgeUnavailable ? bridgeGeneration : null
            }
            securityEpoch={snapshot.securityEpoch}
          >
            {shell}
          </AccountAvatar>
          {feedbackDialog}
        </FileMenuProvider>
      </TaskListProvider>
    </NavigationProvider>
  );
}

/**
 * A page with the connection's notice over it, where the page fills its
 * container: Settings in the overlay layer.
 */
function PageWithNotice({
  notice,
  children,
}: {
  notice: ReactNode;
  children: ReactNode;
}) {
  // Always the same frame, so the page is not mounted again as the notice
  // comes and goes.
  return (
    <div className="page-with-notice">
      {notice}
      {children}
    </div>
  );
}
