import { useEffect, useState } from "react";
import type {
  TaskView,
  RunManifest,
  WorkspaceView,
} from "../../contracts/contracts.ts";
import {
  activeTaskPanelTab,
  closeTaskPanelTab,
  createTaskPanelWorkspaceTab,
  createTaskPanelReviewTab,
  emptyTaskPanelSession,
  emptyTaskPanelTarget,
  openTaskPanelTab,
  reconcileTaskPanelSession,
  selectTaskPanelTab,
  targetToTaskPanelTab,
  type TaskPanelTab,
  type TaskPanelTarget,
} from "./task-panel-state.ts";

export function useTaskPanelTarget(
  task: TaskView | null,
  typedFileChanges: boolean,
  manifest?: readonly RunManifest[],
  workspace: WorkspaceView | null = null,
) {
  const [stored, setSession] = useState(emptyTaskPanelSession);
  function authorizedTab(tab: TaskPanelTab) {
    if (tab.kind !== "workspace") return true;
    return (
      task?.deletionStatus === "idle" &&
      workspace?.authorization === "available" &&
      !workspace.redacted &&
      workspace.id === task.workspaceId &&
      tab.workspaceId === workspace.id &&
      tab.workspaceEpoch === workspace.epoch
    );
  }
  function authorized(current: typeof stored) {
    const tabs = current.tabs.filter(authorizedTab);
    return tabs.length === current.tabs.length ? current : { ...current, tabs };
  }
  const session = reconcileTaskPanelSession(
    authorized(stored),
    task,
    typedFileChanges,
    manifest,
  );
  const activeTab = activeTaskPanelTab(session);
  useEffect(() => {
    setSession((current) =>
      reconcileTaskPanelSession(
        authorized(current),
        task,
        typedFileChanges,
        manifest,
      ),
    );
  }, [task, typedFileChanges, manifest, workspace]);

  function openTab(next: TaskPanelTab | null) {
    if (!next || !authorizedTab(next)) return null;
    setSession((current) =>
      openTaskPanelTab(current, next, task, typedFileChanges, manifest),
    );
    return next;
  }

  return {
    session,
    activeTab,
    target: activeTab ?? emptyTaskPanelTarget,
    openWorkspace(
      taskId: string,
      workspaceId: string,
      workspaceEpoch: string,
      path: string,
    ) {
      openTab(
        createTaskPanelWorkspaceTab(taskId, workspaceId, workspaceEpoch, path),
      );
    },
    openReview(taskId: string, runId: string | null) {
      openTab(createTaskPanelReviewTab(taskId, runId));
    },
    selectTab(tabId: string) {
      setSession((current) => selectTaskPanelTab(current, tabId));
    },
    closeTab(tabId: string) {
      setSession((current) => closeTaskPanelTab(current, tabId));
    },
    selectTarget(next: TaskPanelTarget) {
      if (next.kind === "empty") {
        setSession(emptyTaskPanelSession);
        return null;
      }
      return openTab(targetToTaskPanelTab(next, task));
    },
    clearTarget() {
      setSession(emptyTaskPanelSession);
    },
  };
}
