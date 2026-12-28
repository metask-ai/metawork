import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { FileMenuOutcome, MenuFile } from "../../components/FileMenu.tsx";
import type {
  AppSnapshot,
  FileActionState,
  FilePreviewLoadOptions,
  FileReferenceView,
  FileTarget,
  TaskView,
} from "../../contracts/contracts.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import { useHostCommand } from "../../services/react/host-command.ts";
import {
  isStaleHostCommand,
  settledValue,
} from "../../services/react/settled-value.ts";
import type { FileRequests } from "../../services/requests/files.ts";
import type { OutputRequests } from "../../services/requests/outputs.ts";
import type { WebPageRequests } from "../../services/requests/web-pages.ts";
import { navigationStore } from "../../stores/navigation.ts";
import { useStore } from "../../stores/react/use-store.ts";
import type {
  ChangedFile,
  RunFileChange,
} from "../../stores/file-change-groups.ts";
import { findRunFileReference } from "../../stores/run-file-references.ts";
import { sidePanelFocusReturnTarget } from "./focus-return.ts";
import { webPageAddress } from "./web-page-address.ts";
import {
  createTaskPanelOutputsTab,
  createTaskPanelPreviewTab,
  createTaskPanelReviewTab,
  createTaskPanelWorkspaceTab,
  pageFileTab,
  taskPanelFileTarget,
  type TaskPanelFileTab,
  type TaskPanelTab,
} from "./task-panel-state.ts";
import { useFileChanges, type FileChangesScope } from "./useFileChanges.ts";
import { useFilePreviewTabs } from "./useFilePreviewTabs.ts";
import { useTaskPanelTarget } from "./useTaskPanelTarget.ts";
import { useTaskPanelViewStates } from "./useTaskPanelViewStates.ts";
import { WebPages } from "./web-pages.ts";
import { useWorkspaceFileTree } from "./WorkspaceFileTree.tsx";

/**
 * The Host requests the Task panel sends: `metawork.files`,
 * `metawork.outputs` and `metawork.host.webPages`; none is in
 * `metawork.tasks`.
 */
type TaskPanelHost = {
  files: Pick<FileRequests, "preview" | "diff" | "changes" | "listDirectory">;
  outputs: Pick<OutputRequests, "register">;
  webPages: Pick<
    WebPageRequests,
    "open" | "openFile" | "place" | "act" | "close" | "onEvent"
  >;
};

/** The file a tab shows, whose menu its button opens. */
export function taskPanelFile(tab: TaskPanelTab): MenuFile | null {
  const target = taskPanelFileTarget(tab);
  return target && "displayPath" in tab
    ? { target, displayPath: tab.displayPath }
    : null;
}

export type TaskPanelInput = {
  /** The snapshot the App renders. */
  snapshot: AppSnapshot;
  /** The Task the App shows, and its id, while it shows one. */
  activeTask: TaskView | null;
  activeTaskId: string | null;
  /** Keeps a Run's history read while a tab shows that Run. */
  retainHistory(taskId: string, runId: string): void;
};

/**
 * The Task panel beside the shown Task (features/task-panel): whether it is
 * open, its tabs, the file previews, the review of a Run's file changes,
 * the conversation's outputs and the workspace file tree, with what opens
 * each from the Task's content. The App holds the one instance; the panel's
 * content renders from it in TaskSidePanel.
 *
 * Each read keeps its own latest-request counter: a file preview per tab,
 * what turns changed per opening of the review, a directory per tree scope.
 * A new generation closes them all, as a security invalidation closes the
 * previews and the review.
 */
export function useTaskPanel({
  snapshot,
  activeTask,
  activeTaskId,
  retainHistory,
}: TaskPanelInput) {
  const client: TaskPanelHost = useHostClient();
  const { generation, ready, viewSyncFailed, unavailable } = useHostSession();
  const {
    place: { route, settingsOpen },
  } = useStore(navigationStore);
  const [open, setOpen] = useState(false);
  const [fileTreeOpen, setFileTreeOpen] = useState(false);
  // Registering a change as an output is the panel's one Host command.
  const registration = useHostCommand<FileActionState>();
  const toggleRef = useRef<HTMLButtonElement>(null);
  const openers = useRef(new Map<string, HTMLElement>());
  const activeTaskIdRef = useRef<string | null>(null);
  activeTaskIdRef.current = activeTaskId;
  const focusFrame = useRef(0);
  function focusTab(tabId: string) {
    window.cancelAnimationFrame(focusFrame.current);
    focusFrame.current = window.requestAnimationFrame(() => {
      const tab = [
        ...document.querySelectorAll<HTMLElement>("[data-task-panel-tab-id]"),
      ].find((candidate) => candidate.dataset.taskPanelTabId === tabId);
      // Closing or invalidating the tab before this frame must not move
      // focus to an unrelated control.
      (tab?.querySelector("input") ?? tab)?.focus({
        preventScroll: true,
      });
    });
  }
  function openFilePreview(
    taskId: string,
    runId: string,
    reference: FileReferenceView,
    opener: HTMLButtonElement,
  ) {
    const task = snapshot.tasks.find((candidate) => candidate.id === taskId);
    const run = task?.runs.find((candidate) => candidate.id === runId);
    if (!task || !run || activeTaskIdRef.current !== taskId) return;
    // The reference may come from a Tool page rather than the snapshot; the
    // Host resolves it within this Task and Run either way.
    openReference(
      taskId,
      runId,
      findRunFileReference(run, reference.id) ?? reference,
      opener,
    );
  }
  function openReference(
    taskId: string,
    runId: string,
    selected: FileReferenceView,
    opener: HTMLButtonElement,
  ) {
    const tab = createTaskPanelPreviewTab(taskId, runId, selected);
    setOpen(true);
    openers.current.set(tab.tabId, opener);
    retainHistory(taskId, runId);
    target.openPreview(taskId, runId, selected);
    showFile(tab);
    focusTab(tab.tabId);
  }
  /**
   * Shows a file in its tab as the result it is: an HTML file or a PDF in a
   * page, any other as its preview. Either way it is read now.
   */
  function showFile(tab: TaskPanelFileTab) {
    views.showResult(tab.tabId);
    if (pageFileTab(tab) && webPagesAvailable)
      webPages.openFile(tab.tabId, taskPanelFileTarget(tab)!, tab.displayPath);
    else previews.open(tab);
  }
  /** Shows the source of an HTML file. It opens no web page. */
  function showSource(tab: TaskPanelFileTab) {
    views.setPreviewMode(tab.tabId, "source");
    previews.open(tab);
  }
  function refreshPreview() {
    const active = target.activeTab;
    if (active && "displayPath" in active) previews.open(active);
  }
  /**
   * Opens the review at a turn of the Task, and at one of its files if given.
   * The review stays the one it is when it shows that turn already.
   */
  function openFileChanges(
    taskId: string,
    runId: string,
    opener: HTMLButtonElement,
    displayPath?: string,
  ) {
    if (!snapshot.capabilities.typedFileChanges) return;
    const run = snapshot.tasks
      .find((candidate) => candidate.id === taskId)
      ?.runs.find((candidate) => candidate.id === runId);
    const recorded = run?.fileChanges?.changes ?? [];
    if (!recorded.length || activeTaskIdRef.current !== taskId) return;
    const tab = createTaskPanelReviewTab(taskId, runId);
    setOpen(true);
    openers.current.set(tab.tabId, opener);
    if (reviewTab?.runId !== runId) views.reset(tab.tabId);
    target.openReview(taskId, runId);
    if (
      displayPath &&
      recorded.some((change) => change.displayPath === displayPath)
    )
      fileChanges.focusFile(displayPath);
    else focusTab(tab.tabId);
  }
  /** Shows the changes of another turn, or of every one. */
  function reviewTurn(scope: FileChangesScope) {
    if (!reviewTab || reviewTab.runId === scope) return;
    views.reset(reviewTab.tabId);
    target.openReview(reviewTab.taskId, scope);
  }
  const task = route === "workbench" ? activeTask : null;
  const workspace =
    snapshot.workspaces.find(
      (candidate) => candidate.id === task?.workspaceId,
    ) ?? null;
  const target = useTaskPanelTarget(
    task,
    snapshot.capabilities.typedFileChanges,
    snapshot.taskPage?.runManifest,
    workspace,
  );
  const reviewTab = target.session.tabs.find((tab) => tab.kind === "review");
  const runManifest =
    snapshot.taskPage?.task.id === task?.id
      ? snapshot.taskPage?.runManifest
      : undefined;
  const fileChanges = useFileChanges({
    client: client.files,
    task,
    manifest: runManifest,
    scope: reviewTab?.runId ?? null,
    opened: !!reviewTab,
    showing: open && !settingsOpen && target.activeTab?.kind === "review",
    ready: !unavailable,
  });
  function showConversationOutputs(opener: HTMLButtonElement) {
    if (!task?.conversationOutputs) return;
    const tab = createTaskPanelOutputsTab(task.id);
    openers.current.set(tab.tabId, opener);
    target.selectTarget({ kind: "outputs", taskId: task.id });
    setOpen(true);
    focusTab(tab.tabId);
  }
  const previewTabIds = useMemo(
    () =>
      new Set(
        target.session.tabs.flatMap((tab) =>
          "displayPath" in tab ? [tab.tabId] : [],
        ),
      ),
    [target.session.tabs],
  );
  const tabIds = useMemo(
    () => new Set(target.session.tabs.map((tab) => tab.tabId)),
    [target.session.tabs],
  );
  const loadFilePreview = useCallback(
    (target: FileTarget, options?: FilePreviewLoadOptions) =>
      client.files.preview(target, options),
    [client],
  );
  const previews = useFilePreviewTabs(
    route === "workbench" ? activeTaskId : null,
    previewTabIds,
    loadFilePreview,
  );
  const workspaceFilesAvailable = Boolean(
    task &&
    task.lifecycle === "open" &&
    task.deletionStatus === "idle" &&
    workspace?.authorization === "available" &&
    !workspace.redacted &&
    ready &&
    !viewSyncFailed,
  );
  const treeScope = workspaceFilesAvailable
    ? JSON.stringify([
        task!.id,
        workspace!.id,
        workspace!.epoch,
        snapshot.securityEpoch,
        generation,
      ])
    : null;
  const tree = useWorkspaceFileTree(
    treeScope,
    task?.id ?? null,
    workspace?.id ?? null,
    workspace?.epoch ?? null,
    open && fileTreeOpen && !settingsOpen,
    useCallback(
      (
        taskId: string,
        workspaceId: string,
        workspaceEpoch: string,
        path: string,
        options?: FilePreviewLoadOptions,
      ) =>
        client.files.listDirectory(
          taskId,
          workspaceId,
          workspaceEpoch,
          path,
          options,
        ),
      [client],
    ),
  );
  function openWorkspaceFile(
    path: string,
    opener: HTMLButtonElement | null,
    show: (tab: TaskPanelFileTab) => void = showFile,
  ) {
    if (!workspaceFilesAvailable || !task || !workspace) return;
    const tab = createTaskPanelWorkspaceTab(
      task.id,
      workspace.id,
      workspace.epoch,
      path,
    );
    if (opener) openers.current.set(tab.tabId, opener);
    target.openWorkspace(task.id, workspace.id, workspace.epoch, path);
    show(tab);
    focusTab(tab.tabId);
  }
  /** The file at a path of the shown Task's workspace, for its menu. */
  function workspaceFile(path: string): MenuFile | null {
    if (!workspaceFilesAvailable || !task || !workspace) return null;
    return {
      target: {
        kind: "workspace",
        taskId: task.id,
        workspaceId: workspace.id,
        workspaceEpoch: workspace.epoch,
        path,
      },
      displayPath: path,
    };
  }
  function openConversationWorkspaceFile(
    taskId: string,
    path: string,
    opener: HTMLButtonElement,
  ) {
    if (activeTaskIdRef.current !== taskId || task?.id !== taskId) return;
    setOpen(true);
    openWorkspaceFile(path, opener);
  }
  function openOutputPreview(
    taskId: string,
    path: string,
    opener: HTMLButtonElement,
    videoTarget?: Extract<FileTarget, { kind: "output" }>,
  ) {
    if (!videoTarget)
      return openConversationWorkspaceFile(taskId, path, opener);
    if (activeTaskIdRef.current !== taskId || !workspaceFilesAvailable) return;
    const tab = target.selectTarget(videoTarget);
    if (tab?.kind !== "output") return;
    openers.current.set(tab.tabId, opener);
    previews.open(tab);
    focusTab(tab.tabId);
  }
  /** Opens the source of an output that would otherwise show as a web page. */
  function openOutputSource(
    taskId: string,
    path: string,
    opener: HTMLButtonElement,
  ) {
    if (activeTaskIdRef.current !== taskId || task?.id !== taskId) return;
    setOpen(true);
    openWorkspaceFile(path, opener, showSource);
  }
  // The pages of the web tabs, and of the tabs whose file one shows. They
  // live as long as their tabs, whether or not the panel is open.
  const [webPages] = useState(() => new WebPages(client.webPages));
  const webPagesAvailable = Boolean(task && !unavailable);
  /**
   * Opens a web page in a tab of its own, or an empty tab whose address the
   * user types. A page already open at that address is shown again. False
   * when the panel can open none now.
   */
  function openWebPage(address: string | null, opener: HTMLElement | null) {
    if (!webPagesAvailable || !task) return false;
    const pages = webPages.get();
    const open = address
      ? target.session.tabs.find(
          (tab) => tab.kind === "web" && pages[tab.pageId]?.address === address,
        )
      : undefined;
    if (open) target.selectTab(open.tabId);
    const tab =
      open ??
      target.selectTarget({
        kind: "web",
        taskId: task.id,
        pageId: webPages.create(address),
      });
    if (!tab) return false;
    if (opener) openers.current.set(tab.tabId, opener);
    setOpen(true);
    if (address) focusTab(tab.tabId);
    return true;
  }
  useEffect(() => {
    webPages.onNewWindow = (pageId, address) => {
      const next = webPageAddress(address);
      if (
        next &&
        target.session.tabs.some(
          (tab) => tab.kind === "web" && tab.pageId === pageId,
        )
      )
        openWebPage(next, null);
    };
    webPages.onFileWindow = (pageId, path) => {
      if (
        target.session.tabs.some((tab) => webPages.pageOf(tab.tabId) === pageId)
      )
        openWorkspaceFile(path, null);
    };
  });
  useEffect(
    // An event this build cannot read changes nothing the tab shows.
    () =>
      client.webPages.onEvent(
        (event) => webPages.receive(event),
        () => {},
      ),
    [client, webPages],
  );
  // A new connection comes with no page: the Host closed the old one's. That
  // is known before the tabs go, so none of them is closed again.
  const pagesGeneration = useRef(generation);
  useEffect(() => {
    if (pagesGeneration.current === generation) return;
    pagesGeneration.current = generation;
    webPages.reset();
  }, [generation, webPages]);
  useEffect(() => {
    webPages.retain(
      new Set(target.session.tabs.flatMap((tab) => webPageOf(tab) ?? [])),
    );
  }, [target.session.tabs, webPages]);
  /** The page a tab has: a web tab always, a file tab once it opened one. */
  function webPageOf(tab: TaskPanelTab): string | undefined {
    return tab.kind === "web" ? tab.pageId : webPages.pageOf(tab.tabId);
  }
  const views = useTaskPanelViewStates(tabIds);
  useEffect(() => {
    for (const tabId of openers.current.keys())
      if (!tabIds.has(tabId)) openers.current.delete(tabId);
  }, [tabIds]);
  // A new generation closes every tab: its previews, review and openers
  // belong to the older connection. The first connection has none.
  const previousGeneration = useRef(generation);
  useEffect(() => {
    const previous = previousGeneration.current;
    previousGeneration.current = generation;
    if (previous === "0" || previous === generation) return;
    target.clearTarget();
    previews.clear();
    fileChanges.clear();
    openers.current.clear();
  }, [generation]);
  useEffect(() => {
    openers.current.clear();
  }, [activeTaskId]);
  function dismiss(restoreFocus = true) {
    const panel = document.getElementById("task-panel");
    const focusWasInside = panel?.contains(document.activeElement) === true;
    const activeOpener = target.activeTab
      ? (openers.current.get(target.activeTab.tabId) ?? null)
      : null;
    const focusTarget = sidePanelFocusReturnTarget(
      activeOpener,
      toggleRef.current,
    );
    setOpen(false);
    if (restoreFocus && focusWasInside && focusTarget)
      window.requestAnimationFrame(() => focusTarget.focus());
  }
  function closeTab(tabId: string) {
    const tab = target.session.tabs.find(
      (candidate) => candidate.tabId === tabId,
    );
    if (!tab) return;
    const closingLastTab = target.session.tabs.length === 1;
    const focusTarget = closingLastTab
      ? sidePanelFocusReturnTarget(
          openers.current.get(tabId) ?? null,
          toggleRef.current,
        )
      : null;
    openers.current.delete(tabId);
    if (tab.kind !== "review") previews.close(tabId);
    const page = webPageOf(tab);
    if (page) webPages.close(page);
    target.closeTab(tabId);
    if (closingLastTab) {
      setOpen(false);
      if (focusTarget) window.requestAnimationFrame(() => focusTarget.focus());
      return;
    }
    window.requestAnimationFrame(() => {
      const active = document.querySelector<HTMLElement>(
        '#task-panel [role="tab"][aria-selected="true"], #task-panel .task-panel-header input[type="search"]',
      );
      (active ?? toggleRef.current)?.focus({
        preventScroll: true,
      });
    });
  }
  function toggle(opener: HTMLButtonElement) {
    if (open) {
      dismiss(false);
      return;
    }
    if (
      target.target.kind === "empty" &&
      task?.conversationOutputs &&
      snapshot.capabilities.typedOutputs
    ) {
      showConversationOutputs(opener);
      return;
    }
    setOpen(true);
    if (target.activeTab) focusTab(target.activeTab.tabId);
  }

  /**
   * Records one applied change as an output of the turn that made it, and
   * says what came of it. An answer of an older generation says nothing; one
   * the session could not take was not sent, and fails.
   */
  async function registerOutput(
    { runId, change }: RunFileChange,
    signal: AbortSignal,
  ): Promise<FileMenuOutcome> {
    if (!task) return null;
    try {
      const state = await settledValue(
        registration.run(() =>
          client.outputs.register(task.id, runId, change.id, signal),
        ),
      );
      return state === "cancelled"
        ? null
        : { message: `outputs.state.${state}` };
    } catch (error) {
      if (isStaleHostCommand(error)) return null;
      return { message: "outputs.state.failed" };
    }
  }

  return {
    /** Whether the panel is open beside the Task. */
    open,
    /** The panel's toggle in the Task header: focus returns to it. */
    toggleRef,
    toggle,
    /** Closes the panel; focus returns to what opened its tab if it was in it. */
    dismiss,
    /** The Task the panel is beside: the shown Task, on the Task page. */
    task,
    /** The Task's workspace, and whether its files can be read now. */
    workspace,
    workspaceFilesAvailable,
    /** Opens a file a Run refers to in a preview tab. */
    openFilePreview,
    /** Opens the review of a Run's file changes, at one file if given. */
    openFileChanges,
    /** Opens the Task's outputs, for the Task it names only. */
    showOutputs(taskId: string, opener: HTMLButtonElement) {
      if (task?.id === taskId) showConversationOutputs(opener);
    },
    /** Opens a workspace file the conversation names in a preview tab. */
    openWorkspaceFile: openConversationWorkspaceFile,
    /** A delivered video keeps its output identity while opening and refreshing. */
    openOutputPreview,
    openOutputSource,
    /** Opens a web page in a tab, or an empty one without an address. */
    openWebPage,
    webPagesAvailable,
    /** The pages of the tabs, as the store their views read. */
    webPages,
    /**
     * The page the tab of an HTML file or a PDF shows now; undefined while it
     * shows the source, and for any other tab but a web tab.
     */
    webPageShown(tab: TaskPanelTab): string | undefined {
      return tab.kind === "web" ||
        views.stateFor(tab.tabId).previewMode === "preview"
        ? webPageOf(tab)
        : undefined;
    },
    /** Shows an HTML file's page again as it was left, or opens it. */
    showWebPage(tab: TaskPanelFileTab) {
      if (webPages.pageOf(tab.tabId))
        views.setPreviewMode(tab.tabId, "preview");
      else showFile(tab);
    },
    showSource,
    /**
     * A security invalidation drops what the previews and the review hold.
     * It uses refs and state setters only, so the acceptance hub may call
     * the one of the render it subscribed in.
     */
    securityInvalidated() {
      previews.clear();
      fileChanges.clear();
    },

    // What the panel's content renders from (TaskSidePanel).
    target,
    previews,
    views,
    fileChanges,
    /** Every Run of the Task, loaded or not. */
    runManifest: runManifest ?? [],
    reviewTurn,
    refreshPreview,
    fileTreeOpen,
    toggleFileTree() {
      setFileTreeOpen((open) => !open);
    },
    tree,
    treeScope,
    openTreeFile: openWorkspaceFile,
    treeFile: workspaceFile,
    /**
     * The menu of a file the review lists. Its change is offered as an
     * output where the Host takes it as one.
     */
    changedFile({
      displayPath,
      changes,
    }: Pick<ChangedFile, "displayPath" | "changes">): MenuFile | null {
      const file = workspaceFile(displayPath);
      const last = changes.at(-1);
      if (!file || !last?.change.outputRegistrationAdmitted) return file;
      return {
        ...file,
        register: (signal) => registerOutput(last, signal),
      };
    },
    closeTab,
  };
}

export type TaskPanelControl = ReturnType<typeof useTaskPanel>;
