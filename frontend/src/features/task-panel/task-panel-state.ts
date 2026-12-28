import type {
  FileTarget,
  TaskView,
  RunManifest,
} from "../../contracts/contracts.ts";
import { isHtmlFile, isPdfFile } from "./web-pages.ts";

/** The changes of one turn, or of every turn without a Run. */
type ReviewTarget = { kind: "review"; taskId: string; runId: string | null };

export type TaskPanelTarget =
  | { kind: "empty" }
  | { kind: "outputs"; taskId: string }
  | { kind: "web"; taskId: string; pageId: string }
  | Extract<FileTarget, { kind: "workspace" }>
  | ReviewTarget;

export type TaskPanelReviewTab = ReviewTarget & { tabId: string };

/**
 * A tab that shows one file of the Task's Workspace. Its path is what it is:
 * wherever the file was opened from, it has the one tab.
 */
export type TaskPanelFileTab = {
  kind: "workspace";
  tabId: string;
  taskId: string;
  workspaceId: string;
  workspaceEpoch: string;
  path: string;
  title: string;
  displayPath: string;
};
/** A web page (web-pages.ts); its address and title are the page's own. */
export type TaskPanelWebTab = {
  kind: "web";
  tabId: string;
  taskId: string;
  pageId: string;
};
export type TaskPanelTab =
  | TaskPanelFileTab
  | TaskPanelReviewTab
  | TaskPanelWebTab
  | { kind: "outputs"; taskId: string; tabId: string };

/**
 * The tab, when what it shows is an HTML file: the web page it is, or its
 * source.
 */
export function htmlFileTab(
  tab: TaskPanelTab | null | undefined,
): TaskPanelFileTab | null {
  return tab && "displayPath" in tab && isHtmlFile(tab.displayPath)
    ? tab
    : null;
}

/** The tab, when a page shows its file: an HTML file, or a PDF. */
export function pageFileTab(
  tab: TaskPanelTab | null | undefined,
): TaskPanelFileTab | null {
  return tab && "displayPath" in tab && isPdfFile(tab.displayPath)
    ? tab
    : htmlFileTab(tab);
}

export function taskPanelFileTarget({
  kind,
  taskId,
  workspaceId,
  workspaceEpoch,
  path,
}: TaskPanelFileTab): FileTarget {
  return { kind, taskId, workspaceId, workspaceEpoch, path };
}

export function createTaskPanelOutputsTab(taskId: string): TaskPanelTab {
  return { kind: "outputs", taskId, tabId: tabId(["outputs", taskId]) };
}

export function createTaskPanelWebTab(
  taskId: string,
  pageId: string,
): TaskPanelWebTab {
  return { kind: "web", tabId: tabId(["web", taskId, pageId]), taskId, pageId };
}

export function createTaskPanelWorkspaceTab(
  taskId: string,
  workspaceId: string,
  workspaceEpoch: string,
  path: string,
): TaskPanelFileTab {
  return {
    kind: "workspace",
    tabId: tabId(["workspace", taskId, workspaceId, workspaceEpoch, path]),
    taskId,
    workspaceId,
    workspaceEpoch,
    path,
    displayPath: path,
    title: path.split("/").at(-1) ?? path,
  };
}

export type TaskPanelSession = {
  taskId: string | null;
  tabs: TaskPanelTab[];
  activeTabId: string | null;
};

export const emptyTaskPanelTarget: TaskPanelTarget = { kind: "empty" };
export const emptyTaskPanelSession: TaskPanelSession = {
  taskId: null,
  tabs: [],
  activeTabId: null,
};

function tabId(parts: string[]): string {
  return JSON.stringify(parts);
}

export function createTaskPanelReviewTab(
  taskId: string,
  runId: string | null,
): TaskPanelReviewTab {
  return {
    kind: "review",
    tabId: tabId(["review", taskId]),
    taskId,
    runId,
  };
}

export function activeTaskPanelTab(
  session: TaskPanelSession,
): TaskPanelTab | null {
  return session.tabs.find((tab) => tab.tabId === session.activeTabId) ?? null;
}

function resolveTaskPanelTab(
  tab: TaskPanelTab,
  task: TaskView | null,
  typedFileChanges: boolean,
  manifest?: readonly RunManifest[],
): TaskPanelTab | null {
  if (!task || tab.taskId !== task.id) return null;
  if (tab.kind === "outputs") return task.conversationOutputs ? tab : null;
  if (tab.kind === "web") return tab;
  if (tab.kind === "workspace")
    return task.workspaceId === tab.workspaceId ? tab : null;
  if (!typedFileChanges) return null;
  if (tab.runId === null) return tab;
  const run = task.runs.find((candidate) => candidate.id === tab.runId);
  if (!run)
    return manifest?.some((entry) => entry.id === tab.runId) ? tab : null;
  if (!run.fileChanges?.changes.length) return null;
  return createTaskPanelReviewTab(task.id, run.id);
}

/** A tab's id says all it shows, but for the turn a review is of. */
function sameTaskPanelTab(left: TaskPanelTab, right: TaskPanelTab): boolean {
  return (
    left.tabId === right.tabId &&
    (left.kind === "review" ? left.runId : null) ===
      (right.kind === "review" ? right.runId : null)
  );
}

// Gate the render itself: an effect alone would briefly paint stale details.
export function reconcileTaskPanelSession(
  session: TaskPanelSession,
  task: TaskView | null,
  typedFileChanges: boolean,
  manifest?: readonly RunManifest[],
): TaskPanelSession {
  if (!task || session.taskId !== task.id) return emptyTaskPanelSession;

  const resolved = new Map<string, TaskPanelTab>();
  for (const tab of session.tabs) {
    const next = resolveTaskPanelTab(tab, task, typedFileChanges, manifest);
    if (next) resolved.set(tab.tabId, next);
  }
  const tabs = session.tabs.flatMap((tab) => {
    const next = resolved.get(tab.tabId);
    return next ? [next] : [];
  });
  if (tabs.length === 0)
    return session.tabs.length === 0 && session.activeTabId === null
      ? session
      : { taskId: task.id, tabs: [], activeTabId: null };
  if (session.activeTabId && resolved.has(session.activeTabId)) {
    const unchanged =
      tabs.length === session.tabs.length &&
      tabs.every((tab, index) => sameTaskPanelTab(tab, session.tabs[index]!));
    return unchanged
      ? session
      : { taskId: task.id, tabs, activeTabId: session.activeTabId };
  }

  const removedIndex = session.tabs.findIndex(
    (tab) => tab.tabId === session.activeTabId,
  );
  const candidates = [
    ...session.tabs.slice(Math.max(removedIndex + 1, 0)),
    ...session.tabs.slice(0, Math.max(removedIndex, 0)).reverse(),
  ];
  const fallback = candidates.find((tab) => resolved.has(tab.tabId));
  return {
    taskId: task.id,
    tabs,
    activeTabId: fallback?.tabId ?? tabs[0]!.tabId,
  };
}

export function openTaskPanelTab(
  session: TaskPanelSession,
  next: TaskPanelTab,
  task: TaskView | null,
  typedFileChanges: boolean,
  manifest?: readonly RunManifest[],
): TaskPanelSession {
  // A list of the whole conversation opens tabs for Runs outside the loaded
  // history too: the manifest says such a Run exists.
  const resolved = resolveTaskPanelTab(next, task, typedFileChanges, manifest);
  if (!resolved)
    return reconcileTaskPanelSession(session, task, typedFileChanges, manifest);
  const current =
    session.taskId === resolved.taskId
      ? reconcileTaskPanelSession(session, task, typedFileChanges, manifest)
      : { taskId: resolved.taskId, tabs: [], activeTabId: null };
  const existingIndex =
    resolved.kind === "review"
      ? current.tabs.findIndex((tab) => tab.kind === "review")
      : current.tabs.findIndex((tab) => tab.tabId === resolved.tabId);
  if (existingIndex < 0)
    return {
      taskId: resolved.taskId,
      tabs: [...current.tabs, resolved],
      activeTabId: resolved.tabId,
    };
  const existing = current.tabs[existingIndex]!;
  const tabs = [...current.tabs];
  tabs[existingIndex] =
    resolved.kind === "review"
      ? { ...resolved, tabId: existing.tabId }
      : resolved;
  return { taskId: resolved.taskId, tabs, activeTabId: existing.tabId };
}

export function selectTaskPanelTab(
  session: TaskPanelSession,
  nextTabId: string,
): TaskPanelSession {
  return session.tabs.some((tab) => tab.tabId === nextTabId)
    ? { ...session, activeTabId: nextTabId }
    : session;
}

export function closeTaskPanelTab(
  session: TaskPanelSession,
  closedTabId: string,
): TaskPanelSession {
  const index = session.tabs.findIndex((tab) => tab.tabId === closedTabId);
  if (index < 0) return session;
  const tabs = session.tabs.filter((tab) => tab.tabId !== closedTabId);
  if (session.activeTabId !== closedTabId) return { ...session, tabs };
  return {
    ...session,
    tabs,
    activeTabId: tabs[index]?.tabId ?? tabs[index - 1]?.tabId ?? null,
  };
}

export function targetToTaskPanelTab(
  target: Exclude<TaskPanelTarget, { kind: "empty" }>,
  task: TaskView | null,
): TaskPanelTab | null {
  if (!task || task.id !== target.taskId) return null;
  if (target.kind === "outputs") return createTaskPanelOutputsTab(task.id);
  if (target.kind === "web")
    return createTaskPanelWebTab(task.id, target.pageId);
  if (target.kind === "workspace")
    return target.workspaceId === task.workspaceId
      ? createTaskPanelWorkspaceTab(
          task.id,
          target.workspaceId,
          target.workspaceEpoch,
          target.path,
        )
      : null;
  return target.runId === null ||
    task.runs.some((candidate) => candidate.id === target.runId)
    ? createTaskPanelReviewTab(target.taskId, target.runId)
    : null;
}
