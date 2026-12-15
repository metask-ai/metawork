import { useRef } from "react";
import type {
  AppSnapshot,
  TaskSummary,
  TaskView,
} from "../../../contracts/contracts.ts";
import { useI18n } from "../../../i18n/context.ts";
import { handoffDraftKey } from "../../../stores/handoff-drafts.ts";
import { newTaskDraftStorageId, unscopedNewTaskDraftId } from "../drafts.ts";
import type { HostDraftStore } from "../host-drafts.ts";
import { useNewTaskDrafts, useTaskDrafts } from "../useTaskDrafts.ts";
import { useHandoffDraft } from "./handoff.ts";
import { useSubmissionSessions } from "./submission.ts";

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
};

/**
 * Which Composer draft shows, the scope its actions belong to, and the
 * directory it is in (plan §10.19). An inbox handoff shown in the new task's
 * draft has its own slot and directory, and a new task's submission scope
 * starts over when its creation is let go, so the handoff's selection and
 * the submission sessions are held here. The Composer's Skill catalog is
 * read for the draft's directory, so the App calls this before the catalog
 * and `useComposer` after it.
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
  } = input;
  const { t } = useI18n();
  const handoffDraft = useHandoffDraft({
    draftStore,
    accountScope: snapshot.inbox.accountScope,
    newTaskDraftActive,
  });
  const submissionSessions = useSubmissionSessions();
  const { handoff } = handoffDraft;
  // The new task's draft slot: the handoff's while one shows, else the
  // project's.
  const newTaskDraftId = handoff
    ? handoffDraftKey(handoff.operationId)
    : newTaskDraftStorageId(newTaskDraftActive, draftProjectId);
  // A handoff's directory while its creation's outcome is unknown.
  const pendingWorkspace = handoff?.pendingWorkspace ?? null;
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
    ? `new-task:${newTaskDraftId ?? unscopedNewTaskDraftId}:${submissionSessions.instance(newTaskDraftId ?? unscopedNewTaskDraftId)}`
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
    handoffDraft,
    submissionSessions,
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
