import { useRef } from "react";
import type {
  AppSnapshot,
  TaskSummary,
  TaskView,
} from "../../../contracts/contracts.ts";
import { useI18n } from "../../../i18n/context.ts";
import { unscopedNewTaskDraftId } from "../drafts.ts";
import type { HostDraftStore } from "../host-drafts.ts";
import { useNewTaskDrafts, useTaskDrafts } from "../useTaskDrafts.ts";

export type ComposerDraftsInput = {
  /** The drafts the Host keeps for this page (app/host-drafts.ts). */
  draftStore: HostDraftStore;
  /** The snapshot the App renders: the directories a draft may name. */
  snapshot: AppSnapshot;
  activeTask: TaskView | null;
  activeTaskId: string | null;
  selectedTaskSummary: TaskSummary | undefined;
  /** The new task's draft shows, not a Task's. */
  newTaskDraftActive: boolean;
  /** The project the new task's draft was opened for, if any. */
  draftProjectId: string | null;
  /**
   * The new task's draft slot: the handoff's while one shows, else the
   * project's. The App names it until the handoff moves here (PR 15).
   */
  newTaskDraftId: string | null;
  /** A handoff's directory while its creation's outcome is unknown. */
  pendingWorkspace: string | null;
  /**
   * The instance of a new task draft's submission scope: it grows when a
   * creation is let go, so the next send starts a new scope. The submission
   * counts it, in the App until it moves here (PR 15).
   */
  submissionInstance(draftId: string): number;
};

/**
 * Which Composer draft shows, the scope its actions belong to, and the
 * directory it is in (plan §10.19). The Composer's Skill catalog is read for
 * that directory, so the App calls this before the catalog and `useComposer`
 * after it.
 */
export function useComposerDrafts(input: ComposerDraftsInput) {
  const {
    draftStore,
    snapshot,
    activeTask,
    activeTaskId,
    selectedTaskSummary,
    newTaskDraftActive,
    draftProjectId,
    newTaskDraftId,
    pendingWorkspace,
  } = input;
  const { t } = useI18n();
  const taskDrafts = useTaskDrafts(draftStore, activeTaskId);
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
    ? `new-task:${newTaskDraftId ?? unscopedNewTaskDraftId}:${input.submissionInstance(newTaskDraftId ?? unscopedNewTaskDraftId)}`
    : `task:${activeTaskId ?? "missing"}`;
  const composerDraftScopeRef = useRef(composerDraftScope);
  composerDraftScopeRef.current = composerDraftScope;
  const draftDirectoryId =
    pendingWorkspace ??
    (newTaskDrafts.directory.kind === "explicit"
      ? newTaskDrafts.directory.workspaceId
      : draftProjectId);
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
  return {
    taskDrafts,
    newTaskDrafts,
    newTaskDraftId,
    composerDraft,
    updateComposerDraft,
    composerDraftRef,
    composerDraftScope,
    composerDraftScopeRef,
    draftDirectoryId,
    composerWorkspaceId,
    composerWorkspace,
    composerWorkspaceTitle,
    newTaskWorkspaceReady,
    personalComposerCatalog,
  };
}

export type ComposerDrafts = ReturnType<typeof useComposerDrafts>;
