import type {
  FileReferenceView,
  FileTarget,
  FileVersion,
  TaskView,
  RunManifest,
} from "../../contracts/contracts.ts";
import { findRunFileReference } from "../../stores/run-file-references.ts";

type RunTarget = { taskId: string; runId: string };
/** The changes of one turn, or of every turn without a Run. */
type ReviewTarget = { kind: "review"; taskId: string; runId: string | null };
type OutputTarget = Extract<FileTarget, { kind: "output" }>;
type OutputVersionTarget = Extract<FileTarget, { kind: "outputVersion" }> & {
  version: FileVersion;
};

export type TaskPanelTarget =
  | { kind: "empty" }
  | { kind: "outputs"; taskId: string }
  | OutputTarget
  | OutputVersionTarget
  | {
      kind: "workspace";
      taskId: string;
      workspaceId: string;
      workspaceEpoch: string;
      path: string;
    }
  | (RunTarget & { kind: "preview"; referenceId: string })
  | ReviewTarget;

export type TaskPanelPreviewTab = RunTarget & {
  kind: "preview";
  tabId: string;
  referenceId: string;
  title: string;
  displayPath: string;
};

export type TaskPanelReviewTab = ReviewTarget & { tabId: string };

export type TaskPanelOutputTab = OutputTarget & {
  tabId: string;
  title: string;
  displayPath: string;
};

/** An earlier version of an output: the Host's copy, which never changes. */
export type TaskPanelOutputVersionTab = OutputVersionTarget & {
  tabId: string;
  title: string;
  displayPath: string;
};

export type TaskPanelWorkspaceTab = {
  kind: "workspace";
  tabId: string;
  taskId: string;
  workspaceId: string;
  workspaceEpoch: string;
  path: string;
  title: string;
  displayPath: string;
};
export type TaskPanelTab =
  | TaskPanelPreviewTab
  | TaskPanelReviewTab
  | TaskPanelOutputTab
  | TaskPanelOutputVersionTab
  | TaskPanelWorkspaceTab
  | { kind: "outputs"; taskId: string; tabId: string };

/** The file a tab shows; a review and the outputs list are of no one file. */
export function taskPanelFileTarget(tab: TaskPanelTab): FileTarget | null {
  switch (tab.kind) {
    case "output":
      return outputTarget(tab);
    case "outputVersion":
      return {
        kind: "outputVersion",
        taskId: tab.taskId,
        runId: tab.runId,
        outputId: tab.outputId,
      };
    case "preview":
      return {
        kind: "reference",
        taskId: tab.taskId,
        runId: tab.runId,
        fileReferenceId: tab.referenceId,
      };
    case "workspace":
      return {
        kind: "workspace",
        taskId: tab.taskId,
        workspaceId: tab.workspaceId,
        workspaceEpoch: tab.workspaceEpoch,
        path: tab.path,
      };
    default:
      return null;
  }
}

function outputTarget({
  taskId,
  runId,
  outputId,
}: TaskPanelOutputTab): OutputTarget {
  return { kind: "output", taskId, runId, outputId };
}

function outputPath(
  task: TaskView,
  target: OutputTarget | OutputVersionTarget,
): string | null {
  // The output list also includes Runs outside the loaded history page. It
  // names each output once, under the Run that first showed it: a version
  // names the Run that left it.
  const output = task.conversationOutputs?.find(
    (item) =>
      item.id === target.outputId &&
      (target.kind === "outputVersion" || item.runId === target.runId),
  );
  return output && !output.redacted ? output.displayPath : null;
}

export function createTaskPanelOutputsTab(taskId: string): TaskPanelTab {
  return { kind: "outputs", taskId, tabId: tabId(["outputs", taskId]) };
}

export function createTaskPanelWorkspaceTab(
  taskId: string,
  workspaceId: string,
  workspaceEpoch: string,
  path: string,
): TaskPanelWorkspaceTab {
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

export function createTaskPanelPreviewTab(
  taskId: string,
  runId: string,
  reference: FileReferenceView,
): TaskPanelPreviewTab {
  return {
    kind: "preview",
    tabId: tabId(["preview", taskId, runId, reference.id]),
    taskId,
    runId,
    referenceId: reference.id,
    title: reference.title,
    displayPath: reference.displayPath,
  };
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

export function taskPanelTabTarget(tab: TaskPanelTab): TaskPanelTarget {
  if (tab.kind === "outputs") return { kind: "outputs", taskId: tab.taskId };
  if (tab.kind === "output") return outputTarget(tab);
  if (tab.kind === "outputVersion")
    return {
      kind: "outputVersion",
      taskId: tab.taskId,
      runId: tab.runId,
      outputId: tab.outputId,
      version: tab.version,
    };
  if (tab.kind === "workspace")
    return {
      kind: "workspace",
      taskId: tab.taskId,
      workspaceId: tab.workspaceId,
      workspaceEpoch: tab.workspaceEpoch,
      path: tab.path,
    };
  return tab.kind === "preview"
    ? {
        kind: "preview",
        taskId: tab.taskId,
        runId: tab.runId,
        referenceId: tab.referenceId,
      }
    : { kind: "review", taskId: tab.taskId, runId: tab.runId };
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
  if (tab.kind === "output")
    return outputPath(task, tab) === tab.displayPath ? tab : null;
  if (tab.kind === "workspace")
    return task.workspaceId === tab.workspaceId ? tab : null;
  if (tab.kind === "outputVersion" && outputPath(task, tab) !== tab.displayPath)
    return null;
  if (tab.kind === "review" && !typedFileChanges) return null;
  if (tab.runId === null) return tab;
  const run = task.runs.find((candidate) => candidate.id === tab.runId);
  if (!run)
    return manifest?.some((entry) => entry.id === tab.runId) ? tab : null;
  if (tab.kind === "outputVersion") return tab;
  if (tab.kind === "preview") {
    // A reference read from a Tool page is not in the snapshot. The tab keeps
    // what it showed, and the Host decides on each read whether it still exists.
    const reference = findRunFileReference(run, tab.referenceId);
    return reference
      ? createTaskPanelPreviewTab(task.id, run.id, reference)
      : tab;
  }
  if (!typedFileChanges || !run.fileChanges?.changes.length) return null;
  return createTaskPanelReviewTab(task.id, run.id);
}

function sameTaskPanelTab(left: TaskPanelTab, right: TaskPanelTab): boolean {
  if (
    left.kind === "outputs" ||
    right.kind === "outputs" ||
    left.kind === "output" ||
    right.kind === "output" ||
    left.kind === "outputVersion" ||
    right.kind === "outputVersion"
  )
    return left.tabId === right.tabId;
  if (left.kind === "workspace" || right.kind === "workspace")
    return (
      left.kind === "workspace" &&
      right.kind === "workspace" &&
      left.tabId === right.tabId &&
      left.taskId === right.taskId &&
      left.workspaceId === right.workspaceId &&
      left.workspaceEpoch === right.workspaceEpoch &&
      left.path === right.path
    );
  return (
    left.kind === right.kind &&
    left.tabId === right.tabId &&
    left.taskId === right.taskId &&
    left.runId === right.runId &&
    (left.kind === "review" ||
      (right.kind === "preview" &&
        left.referenceId === right.referenceId &&
        left.title === right.title &&
        left.displayPath === right.displayPath))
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
  if (target.kind === "output") {
    const displayPath = outputPath(task, target);
    if (!displayPath) return null;
    return {
      ...target,
      tabId: tabId(["output", task.id, target.runId, target.outputId]),
      title: displayPath.split("/").at(-1) ?? displayPath,
      displayPath,
    };
  }
  if (target.kind === "outputVersion") {
    const displayPath = outputPath(task, target);
    if (!displayPath) return null;
    return {
      ...target,
      // Turns that left the same version share its tab.
      tabId: tabId([
        "outputVersion",
        task.id,
        target.outputId,
        String(target.version.number),
      ]),
      title: displayPath.split("/").at(-1) ?? displayPath,
      displayPath,
    };
  }
  if (target.kind === "workspace")
    return target.workspaceId === task.workspaceId
      ? createTaskPanelWorkspaceTab(
          task.id,
          target.workspaceId,
          target.workspaceEpoch,
          target.path,
        )
      : null;
  if (target.kind === "review" && target.runId === null)
    return createTaskPanelReviewTab(target.taskId, null);
  const run = task.runs.find((candidate) => candidate.id === target.runId);
  if (!run) return null;
  if (target.kind === "review")
    return createTaskPanelReviewTab(target.taskId, target.runId);
  const reference = findRunFileReference(run, target.referenceId);
  return reference
    ? createTaskPanelPreviewTab(target.taskId, target.runId, reference)
    : null;
}

export function resolveTaskPanelTarget(
  target: TaskPanelTarget,
  task: TaskView | null,
  typedFileChanges: boolean,
): TaskPanelTarget {
  if (target.kind === "empty") return target;
  const tab = targetToTaskPanelTab(target, task);
  return tab && resolveTaskPanelTab(tab, task, typedFileChanges)
    ? target
    : emptyTaskPanelTarget;
}
