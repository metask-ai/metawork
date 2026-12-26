import {
  createContext,
  useCallback,
  useContext,
  useEffect,
  useRef,
  useState,
  type RefObject,
} from "react";
import type { AppSnapshot, TaskSummary } from "../../../contracts/contracts.ts";
import { BridgeCommandTimeoutError } from "../../../services/command-timeout.ts";
import {
  useHostCommand,
  useHostCommandsPending,
} from "../../../services/react/host-command.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";
import {
  isStaleHostCommand,
  settledValue,
} from "../../../services/react/settled-value.ts";
import type { TaskRequests } from "../../../services/requests/tasks.ts";
import { useI18n, type MessageId } from "../../../i18n/context.ts";
import { persistenceRecoveryErrorMessageId } from "../../../i18n/persistence-recovery.ts";
import {
  attentionStatus,
  quietStatus,
  type FeedbackToken,
  type ShellStatus,
  type StatusAudience,
} from "../../../stores/feedback-state.ts";
import { navigationStore } from "../../../stores/navigation.ts";
import { useStore } from "../../../stores/react/use-store.ts";
import { snapshotStore } from "../../../stores/snapshot.ts";
import type { ArchiveNoticeValue } from "../ArchiveNotice.tsx";
import { sharedDeletionRefused } from "../shared-task.ts";
import type { TaskMenuAction } from "../TaskList.tsx";

/** The Host requests the Task list sends: `metawork.tasks`. */
type TaskListHost = {
  tasks: Pick<
    TaskRequests,
    | "rename"
    | "archive"
    | "delete"
    | "setPinned"
    | "setProject"
    | "recoverHistory"
  >;
};

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * The operation feedback, as the Task list writes it: each
 * command begins pending and settles with its result, at the point of its
 * flow main settled it. The feedback store's writer, which only the app
 * layer holds (R8), is handed in.
 */
export type TaskListFeedback = {
  begin(source: string, audience: StatusAudience): FeedbackToken;
  settle(
    token: FeedbackToken,
    status: ShellStatus | null,
    diagnosticSecurityEpoch?: string,
  ): void;
};

export type TaskListInput = {
  /** The snapshot the App renders: the Tasks the list and dialogs show. */
  snapshot: AppSnapshot;
  /** Whether this generation has had its first snapshot. */
  snapshotLoaded: boolean;
  feedback: TaskListFeedback;
  /**
   * The connection's generation now, as the app layer reads it from the
   * Host connection, for an archive or a deletion to tell, after the view
   * it waited for, whether its generation is still the current one.
   */
  generationNow: { readonly current: string };
  /** Opens a Task: a rename opens the Task it renames. */
  openTask(taskId: string): void;
};

/** A rename the person is writing: its Task, the draft, what went wrong. */
export type RenameEditor = {
  taskId: string;
  draft: string;
  message: MessageId | null;
};

export type TaskList = {
  /** A Task's menu entry, from the list: rename, archive or delete. */
  act(task: TaskSummary, action: TaskMenuAction): void;
  /** Moves a Task to a project, or out of one. */
  setProject(task: TaskSummary, projectId: string | null): Promise<void>;
  /** Pins or unpins a Task. */
  setPinned(task: TaskSummary, pinned: boolean): Promise<void>;
  /** Archives or restores a Task. */
  setArchived(archived: boolean, task: TaskSummary): Promise<void>;
  /** Asks the person to confirm a Task's deletion. */
  requestDeletion(task: TaskSummary): void;
  /**
   * Asks the Host to replace the damaged Task history store. Answers null
   * when done, a message to show, or undefined for an answer of an older
   * generation, which shows nothing (ConfirmationNotice's convention). A
   * recheck replaces nothing: that it has begun is all there is to say.
   */
  recoverHistory(
    revision: string,
    purpose?: "replace" | "recheck",
  ): Promise<string | null | undefined>;

  /** The rename being written, and whether it is in flight. */
  rename: {
    editor: RenameEditor | null;
    pending: boolean;
    input: RefObject<HTMLInputElement | null>;
    /** An IME composition is under way: Enter and Escape are its own. */
    composing: RefObject<boolean>;
    setDraft(draft: string): void;
    submit(): Promise<void>;
    close(): void;
  };
  /** A deletion the person is confirming. */
  deletion: {
    /** Asked for: the completion receipt and model setup wait for it. */
    open: boolean;
    target: TaskSummary | null;
    error: MessageId | null;
    pending: boolean;
    confirm(): Promise<void>;
    close(): void;
  };
  /** The notice of an archive, and its undo. */
  notice: {
    value: ArchiveNoticeValue | null;
    disabled: boolean;
    dismiss(): void;
    /** Restores the archived Task; resolves once its restore has ended. */
    undo(): Promise<void> | undefined;
  };
  /** The archived tasks section's own state, kept while Settings closes. */
  archive: {
    query: string;
    setQuery(query: string): void;
    /** An archive or restore that failed, by Task. */
    errors: Record<string, string>;
  };
  /**
   * The snapshot acceptance hub's step for a new generation: the
   * dialogs, the notice and the errors of an older one go.
   */
  startGeneration(): void;
};

/**
 * The Task list's commands and the state that shows them: the rename and
 * delete dialogs, the archive notice, the archived rows' errors and their
 * search. The App holds the one instance and provides it to the views
 * below with TaskListProvider: a deletion is confirmed from the list or
 * Settings, the notice and the archived rows' errors are written by the
 * list, the notice's undo and Settings, and each outlives the view that
 * started it.
 *
 * Rename, archive and delete hold their Task's `task:<id>`
 * through the committed view each waits for, one at a time with the other
 * operations on that Task, whichever feature starts them. An answer that
 * arrives in a newer generation ends a command there: it reads no view and
 * shows nothing.
 */
export function useTaskList({
  snapshot,
  snapshotLoaded,
  feedback,
  generationNow,
  openTask,
}: TaskListInput): TaskList {
  const client: TaskListHost = useHostClient();
  const { t } = useI18n();
  const { unavailable, refresh } = useHostSession();
  const {
    place: { route, settingsOpen },
  } = useStore(navigationStore);
  // A Task's operation, under its key, through the view it waits for.
  const operation = useHostCommand({ exclusive: true });
  // Its Host request: an answer of an older generation ends it there,
  // before any view is read for it.
  const request = useHostCommand();
  const pending = useHostCommandsPending();

  const [archivedQuery, setArchivedQuery] = useState("");
  const [archiveNotice, setArchiveNotice] = useState<ArchiveNoticeValue | null>(
    null,
  );
  const archiveNoticeId = useRef(0);
  const deleteOpener = useRef<HTMLElement | null>(null);
  const [taskArchiveErrors, setTaskArchiveErrors] = useState<
    Record<string, string>
  >({});
  const [renameEditor, setRenameEditor] = useState<RenameEditor | null>(null);
  const renameInput = useRef<HTMLInputElement>(null);
  const renameComposing = useRef(false);
  const [deleteTargetId, setDeleteTargetId] = useState<string | null>(null);
  const [deleteError, setDeleteError] = useState<MessageId | null>(null);
  const deleteDialogRevision = useRef(0);
  // Deletions the Host took on. One that came to nothing after all, because of
  // the copy another application shares, is asked about again with the reason.
  // By Task, the revision that was shown when it was taken on.
  const deletionsUnderWay = useRef(new Map<string, string>());

  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  async function refreshCommittedView() {
    await refresh().catch(() => undefined);
  }
  async function refreshAfterTimeout(error: unknown) {
    if (!(error instanceof BridgeCommandTimeoutError)) return false;
    await refreshCommittedView();
    return true;
  }

  const deleteTarget =
    snapshot.taskIndex.find((task) => task.id === deleteTargetId) ?? null;
  useEffect(() => {
    if (snapshotLoaded && deleteTargetId && !deleteTarget)
      setDeleteTargetId(null);
  }, [snapshotLoaded, deleteTargetId, deleteTarget]);
  useEffect(() => {
    if (!snapshotLoaded) return;
    for (const [id, revision] of deletionsUnderWay.current) {
      if (snapshot.revision === revision) continue;
      const task = snapshot.taskIndex.find((entry) => entry.id === id);
      if (task?.deletionStatus === "deleting") continue;
      if (task && !sharedDeletionRefused(task.sharedCopy)) continue;
      deletionsUnderWay.current.delete(id);
      if (!task || deleteTargetId !== null) continue;
      deleteDialogRevision.current++;
      setDeleteError(null);
      deleteOpener.current = null;
      setDeleteTargetId(id);
    }
  }, [snapshotLoaded, snapshot, deleteTargetId]);
  const noticeTask = snapshot.taskIndex.find(
    (task) => task.id === archiveNotice?.taskId,
  );
  const renameTarget = renameEditor
    ? snapshot.taskIndex.find((task) => task.id === renameEditor.taskId)
    : null;
  const renamePending = renameEditor
    ? pending(`task:${renameEditor.taskId}`)
    : false;
  useEffect(() => {
    if (
      renameEditor &&
      (settingsOpen ||
        route !== "workbench" ||
        (snapshotLoaded &&
          (!renameTarget ||
            renameTarget.archived ||
            renameTarget.historyReadOnly ||
            renameTarget.deletionStatus === "deleting")))
    )
      setRenameEditor(null);
  }, [renameEditor, renameTarget, settingsOpen, route, snapshotLoaded]);

  const startGeneration = useCallback(() => {
    setTaskArchiveErrors({});
    setArchiveNotice(null);
    setRenameEditor(null);
    deleteDialogRevision.current++;
    setDeleteTargetId(null);
    setDeleteError(null);
    deletionsUnderWay.current.clear();
  }, []);

  function closeDeleteConfirmation() {
    deleteDialogRevision.current++;
    setDeleteError(null);
    const targetId = deleteTargetId;
    setDeleteTargetId(null);
    window.requestAnimationFrame(() => {
      if (deleteOpener.current?.isConnected) {
        deleteOpener.current.focus();
        return;
      }
      const archivedRow = document.querySelector<HTMLElement>(
        `[data-archived-task-id="${CSS.escape(targetId ?? "")}"] button`,
      );
      if (archivedRow) {
        archivedRow.focus();
        return;
      }
      const taskRow = document.querySelector<HTMLElement>(
        `[data-task-id="${CSS.escape(targetId ?? "")}"]`,
      );
      if (taskRow) taskRow.focus();
      else
        document.querySelector<HTMLElement>("#settings-archived h2")?.focus();
    });
  }
  function requestTaskDeletion(task: TaskSummary) {
    if (task.deleteBlocker !== null) return;
    deleteDialogRevision.current++;
    setDeleteError(null);
    deleteOpener.current =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;
    setDeleteTargetId(task.id);
  }
  async function changeTaskProject(
    task: TaskSummary,
    projectId: string | null,
  ) {
    if (
      unavailable ||
      task.archived ||
      task.historyReadOnly ||
      task.lifecycle !== "open" ||
      task.deletionStatus === "deleting"
    )
      return;
    const audience = { scope: "task" as const, taskId: task.id };
    const token = feedback.begin(`task:project:${task.id}`, audience);
    const outcome = await request.run(() =>
      client.tasks.setProject(task.id, projectId),
    );
    if (outcome.kind === "settled") {
      const result = outcome.value;
      feedback.settle(
        token,
        result.applied
          ? null
          : attentionStatus("task.project_change_failed", audience, {
              diagnostic: result.reason,
            }),
      );
    } else if (outcome.kind === "failed") {
      const error = outcome.error;
      await refresh().catch(() => undefined);
      const confirmed =
        error instanceof BridgeCommandTimeoutError &&
        snapshotStore.get()?.taskIndex.find((current) => current.id === task.id)
          ?.projectId === projectId;
      feedback.settle(
        token,
        confirmed
          ? null
          : attentionStatus(
              error instanceof BridgeCommandTimeoutError
                ? "task.project_change_not_confirmed"
                : "task.project_change_failed",
              audience,
              { diagnostic: errorText(error) },
            ),
      );
      return;
    } else {
      // Not sent (the session became unavailable after the render that
      // asked): what began ends, with nothing to show. An answer of an older
      // generation reads no view and settles nothing: the new generation
      // reset the feedback it began.
      if (outcome.kind !== "stale") feedback.settle(token, null);
      return;
    }
    await refresh().catch(() => undefined);
  }
  async function setTaskPinned(task: TaskSummary, pinned: boolean) {
    if (
      unavailable ||
      task.historyReadOnly ||
      task.lifecycle !== "open" ||
      task.deletionStatus === "deleting"
    )
      return;
    const audience = { scope: "task" as const, taskId: task.id };
    const token = feedback.begin(`task:pin:${task.id}`, audience);
    const outcome = await request.run(() =>
      client.tasks.setPinned(task.id, pinned),
    );
    if (outcome.kind === "settled") {
      const result = outcome.value;
      feedback.settle(
        token,
        result.applied
          ? null
          : attentionStatus("task.pin_failed", audience, {
              diagnostic: result.reason,
            }),
      );
    } else if (outcome.kind === "failed") {
      const error = outcome.error;
      await refresh().catch(() => undefined);
      const confirmed =
        error instanceof BridgeCommandTimeoutError &&
        snapshotStore.get()?.taskIndex.find((current) => current.id === task.id)
          ?.pinned === pinned;
      feedback.settle(
        token,
        confirmed
          ? null
          : attentionStatus(
              error instanceof BridgeCommandTimeoutError
                ? "task.pin_not_confirmed"
                : "task.pin_failed",
              audience,
              { diagnostic: errorText(error) },
            ),
      );
      return;
    } else {
      // Not sent (the session became unavailable after the render that
      // asked): what began ends, with nothing to show. An answer of an older
      // generation reads no view and settles nothing: the new generation
      // reset the feedback it began.
      if (outcome.kind !== "stale") feedback.settle(token, null);
      return;
    }
    await refresh().catch(() => undefined);
  }
  function closeRenameDialog() {
    if (renameEditor && !pending(`task:${renameEditor.taskId}`)) {
      setRenameEditor(null);
    }
  }
  async function renameTask() {
    const editor = renameEditor;
    const task = editor
      ? snapshotStore.get()?.taskIndex.find((task) => task.id === editor.taskId)
      : null;
    if (
      !editor ||
      !task ||
      task.archived ||
      task.historyReadOnly ||
      task.deletionStatus === "deleting" ||
      unavailable ||
      renameComposing.current ||
      !editor.draft.trim()
    )
      return;
    const taskId = task.id;
    await operation.run(
      async () => {
        const outcome = await request.run(() =>
          client.tasks.rename(taskId, editor.draft.trim()),
        );
        if (outcome.kind === "settled") {
          setRenameEditor((current) => (current === editor ? null : current));
          await refreshCommittedView();
          return;
        }
        // An answer of an older generation reads no view and shows nothing.
        if (outcome.kind !== "failed") return;
        if (await refreshAfterTimeout(outcome.error)) {
          const confirmed =
            snapshotStore.get()?.taskIndex.find((entry) => entry.id === taskId)
              ?.title === editor.draft.trim();
          setRenameEditor((current) =>
            current !== editor
              ? current
              : confirmed
                ? null
                : { ...editor, message: "task.rename_unconfirmed" },
          );
          return;
        }
        await refresh().catch(() => undefined);
        setRenameEditor((current) =>
          current === editor
            ? { ...editor, message: "task.rename_failed" }
            : current,
        );
      },
      { key: `task:${taskId}` },
    );
  }
  function publishArchiveResult(taskId: string, archived: boolean) {
    const task = snapshotStore
      .get()
      ?.taskIndex.find((entry) => entry.id === taskId);
    if (!task || task.archived !== archived) return;
    if (archived)
      setArchiveNotice({
        id: ++archiveNoticeId.current,
        taskId,
        kind: "archived",
      });
    else
      setArchiveNotice((current) =>
        current?.taskId === taskId ? null : current,
      );
  }
  async function setArchived(archived: boolean, task: TaskSummary) {
    if (unavailable || task.archiveBlocker !== null) return;
    const taskId = task.id;
    const generation = generationNow.current;
    const current = () => generation === generationNow.current;
    await operation.run(
      async () => {
        const feedbackToken = feedback.begin(`task-archive:${taskId}`, {
          scope: "task",
          taskId,
        });
        setTaskArchiveErrors((current) => ({ ...current, [taskId]: "" }));
        const outcome = await request.run(() =>
          client.tasks.archive(taskId, archived),
        );
        // An answer of an older generation shows nothing.
        if (outcome.kind === "failed") {
          const error = outcome.error;
          if (await refreshAfterTimeout(error)) {
            if (!current()) return;
            publishArchiveResult(taskId, archived);
            if (
              snapshotStore.get()?.taskIndex.find((item) => item.id === taskId)
                ?.archived !== archived
            ) {
              setTaskArchiveErrors((current) => ({
                ...current,
                [taskId]: t("task.archive_unconfirmed"),
              }));
              if (archived)
                setArchiveNotice({
                  id: ++archiveNoticeId.current,
                  taskId,
                  kind: "unconfirmed",
                });
            }
            feedback.settle(
              feedbackToken,
              quietStatus(
                "task.archive_unconfirmed",
                { scope: "task", taskId },
                { diagnostic: errorText(error) },
              ),
              snapshot.securityEpoch,
            );
            return;
          }
          if (archived)
            setArchiveNotice({
              id: ++archiveNoticeId.current,
              taskId,
              kind: "failed",
            });
          await refresh().catch(() => undefined);
          if (!current()) return;
          setTaskArchiveErrors((current) => ({
            ...current,
            [taskId]: t(
              archived ? "task.archive_failed" : "task.restore_failed",
            ),
          }));
          feedback.settle(
            feedbackToken,
            quietStatus(
              archived ? "task.archive_failed" : "task.restore_failed",
              { scope: "task", taskId },
              { diagnostic: errorText(error) },
            ),
            snapshot.securityEpoch,
          );
          return;
        }
        if (outcome.kind !== "settled") return;
        await refreshCommittedView();
        if (!current()) return;
        publishArchiveResult(taskId, archived);
        feedback.settle(feedbackToken, null);
      },
      { key: `task:${taskId}` },
    );
  }
  async function deleteTask(task = deleteTarget) {
    if (!task || unavailable || task.deleteBlocker !== null) return;
    const taskId = task.id;
    await operation.run(
      async () => {
        const feedbackToken = feedback.begin(`task-delete:${taskId}`, {
          scope: "task",
          taskId,
        });
        const dialogRevision = deleteDialogRevision.current;
        const generation = generationNow.current;
        const current = () =>
          generation === generationNow.current &&
          dialogRevision === deleteDialogRevision.current;
        setDeleteError(null);
        const outcome = await request.run(() => client.tasks.delete(taskId));
        if (outcome.kind === "settled") {
          if (generation === generationNow.current && task.sharedCopy)
            deletionsUnderWay.current.set(taskId, snapshot.revision);
          if (current()) setDeleteTargetId(null);
          feedback.settle(feedbackToken, null);
          await refreshCommittedView();
          return;
        }
        // An answer of an older generation reads no view and shows nothing.
        if (outcome.kind !== "failed") return;
        const error = outcome.error;
        if (await refreshAfterTimeout(error)) {
          if (current()) setDeleteError("task.delete_unconfirmed");
          feedback.settle(
            feedbackToken,
            quietStatus(
              "task.delete_unconfirmed",
              { scope: "task", taskId },
              { diagnostic: errorText(error) },
            ),
            snapshot.securityEpoch,
          );
          return;
        }
        await refresh().catch(() => undefined);
        if (current()) setDeleteError("task.delete_failed");
        feedback.settle(
          feedbackToken,
          quietStatus(
            "task.delete_failed",
            { scope: "task", taskId },
            { diagnostic: errorText(error) },
          ),
          snapshot.securityEpoch,
        );
      },
      { key: `task:${taskId}` },
    );
  }
  function handleTaskAction(task: TaskSummary, action: TaskMenuAction) {
    if (action === "rename") {
      renameComposing.current = false;
      openTask(task.id);
      setRenameEditor({ taskId: task.id, draft: task.title, message: null });
      return;
    }
    if (action === "archive") {
      void setArchived(!task.archived, task);
      return;
    }
    requestTaskDeletion(task);
  }
  async function recoverHistory(
    revision: string,
    purpose: "replace" | "recheck" = "replace",
  ) {
    let result;
    try {
      result = await settledValue(
        request.run(() => client.tasks.recoverHistory(revision)),
      );
    } catch (error) {
      // An older generation's answer shows nothing.
      if (isStaleHostCommand(error)) return undefined;
      throw error;
    }
    if (result.outcome === "recovered") return null;
    if (purpose === "recheck" && result.outcome === "outcome_unknown")
      return t("persistence.recheck.begun");
    return t(persistenceRecoveryErrorMessageId(result.outcome));
  }

  return {
    act: handleTaskAction,
    setProject: changeTaskProject,
    setPinned: setTaskPinned,
    setArchived,
    requestDeletion: requestTaskDeletion,
    recoverHistory,
    rename: {
      editor: renameEditor,
      pending: renamePending,
      input: renameInput,
      composing: renameComposing,
      setDraft: (draft) =>
        setRenameEditor((current) =>
          current ? { ...current, draft, message: null } : current,
        ),
      submit: renameTask,
      close: closeRenameDialog,
    },
    deletion: {
      open: deleteTargetId !== null,
      target: deleteTarget,
      error: deleteError,
      pending: deleteTarget ? pending(`task:${deleteTarget.id}`) : false,
      confirm: () => deleteTask(),
      close: closeDeleteConfirmation,
    },
    notice: {
      value: archiveNotice,
      disabled:
        unavailable ||
        !noticeTask ||
        !noticeTask.archived ||
        noticeTask.archiveBlocker !== null ||
        pending(`task:${noticeTask.id}`),
      dismiss: () => setArchiveNotice(null),
      undo() {
        if (!archiveNotice) return undefined;
        const taskId = archiveNotice.taskId;
        const task = snapshotStore
          .get()
          ?.taskIndex.find((entry) => entry.id === taskId);
        if (!task?.archived) return undefined;
        return setArchived(false, task);
      },
    },
    archive: {
      query: archivedQuery,
      setQuery: setArchivedQuery,
      errors: taskArchiveErrors,
    },
    startGeneration,
  };
}

const TaskListContext = createContext<TaskList | null>(null);

/** Provides the App's Task list to the views below it. */
export const TaskListProvider = TaskListContext.Provider;

/** The Task list the App provides. */
export function useTaskListContext(): TaskList {
  const taskList = useContext(TaskListContext);
  if (!taskList) throw new Error("The Task list needs a TaskListProvider");
  return taskList;
}
