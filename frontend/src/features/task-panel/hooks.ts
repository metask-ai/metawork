import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { MenuFile } from "../../components/FileMenu.tsx";
import type {
  AppSnapshot,
  FileChangeDiffResult,
  FileActionState,
  FileChangeView,
  FilePreviewLoadOptions,
  FileReferenceView,
  FileTarget,
  FileVersion,
  TaskView,
} from "../../contracts/contracts.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import { useHostCommand } from "../../services/react/host-command.ts";
import { settledValue } from "../../services/react/settled-value.ts";
import type { FileRequests } from "../../services/requests/files.ts";
import type { OutputRequests } from "../../services/requests/outputs.ts";
import { navigationStore } from "../../stores/navigation.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { findRunFileReference } from "../../stores/run-file-references.ts";
import type { FileChangeFocus } from "./FileChangesView.tsx";
import { sidePanelFocusReturnTarget } from "./focus-return.ts";
import {
  createTaskPanelOutputsTab,
  createTaskPanelPreviewTab,
  createTaskPanelReviewTab,
  createTaskPanelWorkspaceTab,
  taskPanelFileTarget,
  type TaskPanelTab,
} from "./task-panel-state.ts";
import { useFilePreviewTabs } from "./useFilePreviewTabs.ts";
import { useTaskPanelTarget } from "./useTaskPanelTarget.ts";
import { useTaskPanelViewStates } from "./useTaskPanelViewStates.ts";
import { useWorkspaceFileTree } from "./WorkspaceFileTree.tsx";

/**
 * The Host requests the Task panel sends: `metawork.files` and
 * `metawork.outputs`; none is in `metawork.tasks`.
 */
type TaskPanelHost = {
  files: Pick<FileRequests, "preview" | "diff" | "listDirectory">;
  outputs: Pick<OutputRequests, "register">;
};

type FileChangeDiffUiState =
  | {
      phase: "idle";
      diff: null;
      requestGeneration?: undefined;
    }
  | {
      phase: "loading";
      diff: null;
      requestGeneration: number;
    }
  | {
      phase: "settled";
      diff: FileChangeDiffResult;
      requestGeneration: number;
    }
  | {
      phase: "failed";
      diff: null;
      requestGeneration: number;
    };
type FileChangesIdentity = {
  taskId: string;
  runId: string;
  changes: FileChangeView[];
  sessionGeneration: number;
  diffs: Record<string, FileChangeDiffUiState>;
  focus: FileChangeFocus | null;
};
export type FileChangesUiState =
  | {
      kind: "closed";
    }
  | (FileChangesIdentity & {
      kind: "open";
    });
function orderedFileChanges(changes: FileChangeView[]): FileChangeView[] {
  return [...changes].sort((left, right) => {
    const leftOrder = BigInt(left.order);
    const rightOrder = BigInt(right.order);
    return leftOrder < rightOrder ? -1 : leftOrder > rightOrder ? 1 : 0;
  });
}

/** The file a tab shows, whose menu its button opens. */
export function taskPanelFile(tab: TaskPanelTab): MenuFile | null {
  const target = taskPanelFileTarget(tab);
  if (!target || !("displayPath" in tab)) return null;
  const { displayPath } = tab;
  if (tab.kind !== "outputVersion") return { target, displayPath };
  return tab.version.unavailable
    ? null
    : { target, displayPath, keptCopy: tab.runId };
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
 * Each read keeps its own latest-request counter: a
 * file preview per tab, a change's diff per review session, a directory
 * per tree scope. A new generation closes them all, as a security
 * invalidation closes the previews and the review.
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
  const [fileChanges, setFileChanges] = useState<FileChangesUiState>({
    kind: "closed",
  });
  // Registering a change as an output is the panel's one Host command.
  const registration = useHostCommand<FileActionState>();
  const fileChangesGeneration = useRef(0);
  const fileChangeRequestGeneration = useRef(0);
  const fileChangeFocusRequest = useRef(0);
  const fileChangeRequestsInFlight = useRef(new Set<string>());
  const toggleRef = useRef<HTMLButtonElement>(null);
  const openers = useRef(new Map<string, HTMLButtonElement | null>());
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
    views.showResult(tab.tabId);
    openers.current.set(tab.tabId, opener);
    retainHistory(taskId, runId);
    target.openPreview(taskId, runId, selected);
    previews.open(taskId, runId, selected);
    focusTab(tab.tabId);
  }
  function refreshPreview() {
    const active = target.activeTab;
    if (
      active?.kind === "workspace" ||
      active?.kind === "output" ||
      active?.kind === "outputVersion"
    ) {
      previews.openFile(active);
      return;
    }
    if (!active || active.kind !== "preview") return;
    previews.open(active.taskId, active.runId, {
      id: active.referenceId,
      title: active.title,
      displayPath: active.displayPath,
    });
  }
  function clearFileChanges() {
    fileChangesGeneration.current += 1;
    fileChangeRequestsInFlight.current.clear();
    setFileChanges({ kind: "closed" });
  }
  function requestFileChangeDiff(
    taskId: string,
    runId: string,
    change: FileChangeView,
    sessionGeneration: number,
  ) {
    if (fileChangesGeneration.current !== sessionGeneration) return;
    const requestKey = `${sessionGeneration}:${change.id}`;
    if (fileChangeRequestsInFlight.current.has(requestKey)) return;
    const requestGeneration = fileChangeRequestGeneration.current + 1;
    fileChangeRequestGeneration.current = requestGeneration;
    const updateDiff = (next: FileChangeDiffUiState) =>
      setFileChanges((current) => {
        if (
          current.kind === "closed" ||
          current.taskId !== taskId ||
          current.runId !== runId ||
          current.sessionGeneration !== sessionGeneration ||
          !current.changes.some((candidate) => candidate.id === change.id)
        )
          return current;
        return {
          ...current,
          diffs: { ...current.diffs, [change.id]: next },
        };
      });
    if (!change.diffAvailable) {
      updateDiff({
        phase: "settled",
        requestGeneration,
        diff: {
          status: "unavailable",
          reason: "not_recorded",
          content: "",
        },
      });
      return;
    }
    fileChangeRequestsInFlight.current.add(requestKey);
    updateDiff({ phase: "loading", diff: null, requestGeneration });
    void client.files
      .diff(taskId, runId, change.id)
      .then((diff) => {
        if (
          fileChangesGeneration.current !== sessionGeneration ||
          activeTaskIdRef.current !== taskId
        )
          return;
        setFileChanges((current) => {
          if (
            current.kind === "closed" ||
            current.taskId !== taskId ||
            current.runId !== runId ||
            current.sessionGeneration !== sessionGeneration ||
            current.diffs[change.id]?.requestGeneration !== requestGeneration
          )
            return current;
          return {
            ...current,
            diffs: {
              ...current.diffs,
              [change.id]: { phase: "settled", requestGeneration, diff },
            },
          };
        });
      })
      .catch(() => {
        if (
          fileChangesGeneration.current !== sessionGeneration ||
          activeTaskIdRef.current !== taskId
        )
          return;
        setFileChanges((current) => {
          if (
            current.kind === "closed" ||
            current.taskId !== taskId ||
            current.runId !== runId ||
            current.sessionGeneration !== sessionGeneration ||
            current.diffs[change.id]?.requestGeneration !== requestGeneration
          )
            return current;
          return {
            ...current,
            diffs: {
              ...current.diffs,
              [change.id]: { phase: "failed", diff: null, requestGeneration },
            },
          };
        });
      })
      .finally(() => {
        fileChangeRequestsInFlight.current.delete(requestKey);
      });
  }
  function openFileChanges(
    taskId: string,
    runId: string,
    opener: HTMLButtonElement,
    displayPath?: string,
  ) {
    if (!snapshot.capabilities.typedFileChanges) return;
    const task = snapshot.tasks.find((candidate) => candidate.id === taskId);
    const run = task?.runs.find((candidate) => candidate.id === runId);
    const recorded = run?.fileChanges;
    if (
      !task ||
      !run ||
      !recorded ||
      recorded.changes.length === 0 ||
      activeTaskIdRef.current !== taskId
    )
      return;
    const focus =
      displayPath &&
      recorded.changes.some((change) => change.displayPath === displayPath)
        ? {
            displayPath,
            requestId: ++fileChangeFocusRequest.current,
          }
        : null;
    const changes = orderedFileChanges(recorded.changes);
    const tab = createTaskPanelReviewTab(taskId, runId);
    setOpen(true);
    openers.current.set(tab.tabId, opener);
    const existingReview = target.session.tabs.find(
      (tab) => tab.kind === "review",
    );
    if (existingReview?.runId !== runId) views.reset(tab.tabId);
    retainHistory(taskId, runId);
    target.openReview(taskId, runId);
    if (focus) views.setFileExpanded(tab.tabId, focus.displayPath, true);
    if (
      existingReview?.runId === runId &&
      fileChanges.kind === "open" &&
      fileChanges.taskId === taskId &&
      fileChanges.runId === runId
    ) {
      setFileChanges((current) =>
        current.kind === "open" &&
        current.taskId === taskId &&
        current.runId === runId
          ? { ...current, focus }
          : current,
      );
      if (focus) {
        const focusedChange = changes.find(
          (change) => change.displayPath === focus.displayPath,
        );
        if (focusedChange) loadFileChangeDiff(focusedChange);
      }
      if (!focus) focusTab(tab.tabId);
      return;
    }
    const sessionGeneration = fileChangesGeneration.current + 1;
    fileChangesGeneration.current = sessionGeneration;
    fileChangeRequestsInFlight.current.clear();
    setFileChanges({
      kind: "open",
      taskId,
      runId,
      changes,
      sessionGeneration,
      focus,
      diffs: Object.fromEntries(
        changes.map((change) => [change.id, { phase: "idle", diff: null }]),
      ),
    });
    requestFileChangeDiff(
      taskId,
      runId,
      (focus
        ? changes.find((change) => change.displayPath === focus.displayPath)
        : null) ?? changes[0]!,
      sessionGeneration,
    );
    if (!focus) focusTab(tab.tabId);
  }
  function loadFileChangeDiff(change: FileChangeView) {
    if (fileChanges.kind === "closed") return;
    const current = fileChanges.diffs[change.id];
    if (
      !current ||
      current.phase === "loading" ||
      (current.phase === "settled" &&
        !(
          current.diff.status === "unavailable" &&
          current.diff.reason === "capacity"
        ))
    )
      return;
    requestFileChangeDiff(
      fileChanges.taskId,
      fileChanges.runId,
      change,
      fileChanges.sessionGeneration,
    );
  }
  useEffect(() => {
    clearFileChanges();
  }, [activeTaskId]);
  useEffect(() => {
    setFileChanges((current) => {
      if (current.kind === "closed") return current;
      const task = snapshot.tasks.find(
        (candidate) => candidate.id === current.taskId,
      );
      if (
        !task &&
        snapshot.taskIndex.some((entry) => entry.id === current.taskId)
      )
        return current;
      const run = task?.runs.find(
        (candidate) => candidate.id === current.runId,
      );
      if (
        !run &&
        snapshot.taskPage?.task.id === current.taskId &&
        snapshot.taskPage.runManifest.some(
          (entry) => entry.id === current.runId,
        )
      )
        return current;
      const recorded = run?.fileChanges;
      if (!task || !run || !recorded || recorded.changes.length === 0) {
        fileChangesGeneration.current += 1;
        fileChangeRequestsInFlight.current.clear();
        return { kind: "closed" };
      }
      const changes = orderedFileChanges(recorded.changes);
      const diffs = Object.fromEntries(
        changes.map((change) => [
          change.id,
          current.diffs[change.id] ?? { phase: "idle", diff: null },
        ]),
      );
      return {
        ...current,
        changes,
        diffs,
      };
    });
  }, [snapshot.revision, snapshot.tasks, snapshot.taskIndex]);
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
  function openWorkspaceFile(path: string, opener: HTMLButtonElement | null) {
    if (!workspaceFilesAvailable || !task || !workspace) return;
    const tab = createTaskPanelWorkspaceTab(
      task.id,
      workspace.id,
      workspace.epoch,
      path,
    );
    views.showResult(tab.tabId);
    openers.current.set(tab.tabId, opener);
    target.openWorkspace(task.id, workspace.id, workspace.epoch, path);
    previews.openFile(tab);
    focusTab(tab.tabId);
  }
  function workspaceTreeFile(path: string): MenuFile | null {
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
    opener: HTMLButtonElement | null,
  ) {
    if (activeTaskIdRef.current !== taskId || task?.id !== taskId) return;
    setOpen(true);
    openWorkspaceFile(path, opener);
  }
  function openOutputPreview(
    taskId: string,
    path: string,
    opener: HTMLButtonElement | null,
    videoTarget?: Extract<FileTarget, { kind: "output" }>,
  ) {
    if (!videoTarget)
      return openConversationWorkspaceFile(taskId, path, opener);
    if (activeTaskIdRef.current !== taskId || !workspaceFilesAvailable) return;
    const tab = target.selectTarget(videoTarget);
    if (tab?.kind !== "output") return;
    openers.current.set(tab.tabId, opener);
    previews.openFile(tab);
    focusTab(tab.tabId);
  }
  function openOutputVersion(
    version: Extract<FileTarget, { kind: "outputVersion" }>,
    named: FileVersion,
    opener: HTMLButtonElement,
  ) {
    if (activeTaskIdRef.current !== version.taskId || !workspaceFilesAvailable)
      return;
    const tab = target.selectTarget({ ...version, version: named });
    if (tab?.kind !== "outputVersion") return;
    setOpen(true);
    openers.current.set(tab.tabId, opener);
    // With no copy there is nothing to read: the tab says why.
    if (!named.unavailable) previews.openFile(tab);
    focusTab(tab.tabId);
  }
  function openLatestOutput(
    taskId: string,
    outputId: string,
    opener: HTMLButtonElement | null,
  ) {
    const output =
      task?.id === taskId &&
      task.conversationOutputs?.find((item) => item.id === outputId);
    if (!output || output.redacted) return;
    setOpen(true);
    openOutputPreview(
      taskId,
      output.displayPath,
      opener,
      output.kind === "video"
        ? { kind: "output", taskId, runId: output.runId, outputId }
        : undefined,
    );
  }
  const views = useTaskPanelViewStates(tabIds);
  useEffect(() => {
    for (const tabId of openers.current.keys())
      if (!tabIds.has(tabId)) openers.current.delete(tabId);
  }, [tabIds]);
  const reviewTab = target.session.tabs.find((tab) => tab.kind === "review");
  useEffect(() => {
    if (
      !reviewTab ||
      (fileChanges.kind === "open" &&
        (fileChanges.taskId !== reviewTab.taskId ||
          fileChanges.runId !== reviewTab.runId))
    )
      clearFileChanges();
  }, [reviewTab?.taskId, reviewTab?.runId]);
  // A new generation closes every tab: its previews, review and openers
  // belong to the older connection. The first connection has none.
  const previousGeneration = useRef(generation);
  useEffect(() => {
    const previous = previousGeneration.current;
    previousGeneration.current = generation;
    if (previous === "0" || previous === generation) return;
    target.clearTarget();
    previews.clear();
    clearFileChanges();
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
    else clearFileChanges();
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
    /** Opens what a Run left in an output that holds other content by now. */
    openOutputVersion,
    /** Opens an output of the Task as it is now. */
    openLatestOutput,
    /** The same from a version's own tab: focus still returns to its opener. */
    openLatestOfVersion() {
      const active = target.activeTab;
      if (active?.kind === "outputVersion")
        openLatestOutput(
          active.taskId,
          active.outputId,
          openers.current.get(active.tabId) ?? null,
        );
    },
    /**
     * A security invalidation drops what the previews and the review hold.
     * It uses refs and state setters only, so the acceptance hub may call
     * the one of the render it subscribed in.
     */
    securityInvalidated() {
      previews.clear();
      clearFileChanges();
    },

    // What the panel's content renders from (TaskSidePanel).
    target,
    previews,
    views,
    fileChanges,
    loadFileChangeDiff,
    fileChangeFocusHandled(requestId: number) {
      setFileChanges((current) =>
        current.kind === "open" && current.focus?.requestId === requestId
          ? { ...current, focus: null }
          : current,
      );
    },
    /**
     * Whether a change can be registered as an output now: only while the
     * session can take commands. The review's button is unavailable
     * otherwise, and available again as soon as the session is.
     */
    outputRegistrationAvailable: !unavailable,
    /**
     * Records one applied change of the reviewed Run as an output. An
     * answer of an older generation rejects with StaleHostCommandError,
     * which the review shows nothing for; one the session could not take
     * was not sent, and fails.
     */
    registerOutput(
      taskId: string,
      runId: string,
      changeId: string,
      signal: AbortSignal,
    ) {
      return settledValue(
        registration.run(() =>
          client.outputs.register(taskId, runId, changeId, signal),
        ),
      );
    },
    refreshPreview,
    fileTreeOpen,
    toggleFileTree() {
      setFileTreeOpen((open) => !open);
    },
    tree,
    treeScope,
    openTreeFile: openWorkspaceFile,
    treeFile: workspaceTreeFile,
    closeTab,
  };
}

export type TaskPanelControl = ReturnType<typeof useTaskPanel>;
