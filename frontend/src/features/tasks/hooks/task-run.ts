import { useCallback, useEffect, useRef, useState } from "react";
import type {
  AppSnapshot,
  FilePreviewLoadOptions,
  FileTarget,
  InputDelivery,
  MediaTarget,
  SendInputReason,
  SendInputResult,
  TaskCompactReason,
  TaskView,
} from "../../../contracts/contracts.ts";
import type { MessageQuote } from "../../../contracts/message-quotes.ts";
import type { BridgeClient } from "../../../services/client.ts";
import { BridgeCommandTimeoutError } from "../../../services/command-timeout.ts";
import { useHostCommand } from "../../../services/react/host-command.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";
import type { FileRequests } from "../../../services/requests/files.ts";
import type { MediaRequests } from "../../../services/requests/media.ts";
import type { TaskRequests } from "../../../services/requests/tasks.ts";
import { useI18n, type MessageId } from "../../../i18n/context.ts";
import {
  attentionStatus,
  noticeStatus,
  type FeedbackToken,
  type ShellStatus,
  type StatusAudience,
} from "../../../stores/feedback-state.ts";
import { taskHasWork } from "../../../stores/selectors.ts";
import { snapshotStore } from "../../../stores/snapshot.ts";
import {
  earlierHistoryGoal,
  historyProgress,
  narrowHistoryGoals,
  type HistoryGoal,
} from "../history.ts";
import { createTaskReadingMemory } from "../TaskContent.tsx";

/**
 * The Host requests the Run sends: its commands in `metawork.tasks`,
 * the previews and descriptions of its files in `metawork.files`, the
 * thumbnails of the images a message was sent with in `metawork.media`, and
 * the receipt read of a resend whose answer was lost.
 */
type TaskRunHost = {
  tasks: Pick<
    TaskRequests,
    | "process"
    | "retryInput"
    | "discardInputRetry"
    | "deleteInput"
    | "recover"
    | "restartExecution"
    | "editInput"
    | "retrySessionClose"
    | "compact"
  >;
  files: Pick<FileRequests, "preview" | "describe">;
  media: Pick<MediaRequests, "thumbnail">;
} & Pick<BridgeClient, "fetchSnapshot">;

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

function mutationReasonMessageId(
  reason: SendInputReason | TaskCompactReason,
): MessageId {
  return `mutation.reason.${reason}`;
}

/**
 * A new operation identity for a resend or an edit: the Host takes any
 * bounded printable identity (the Composer makes its own the same way).
 */
function newOperationId(): string {
  return Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}

/**
 * The operation feedback, as the Run writes it: each command
 * begins pending and settles with its result. The feedback store's writer,
 * which only the app layer holds (R8), is handed in.
 */
export type TaskRunFeedback = {
  begin(source: string, audience: StatusAudience): FeedbackToken;
  settle(
    token: FeedbackToken,
    status: ShellStatus | null,
    diagnosticSecurityEpoch?: string,
  ): void;
};

export type TaskRunInput = {
  /** The snapshot the App renders: the shown Task's page and its history. */
  snapshot: AppSnapshot;
  /** The Task shown in the workbench, if any. */
  activeTask: TaskView | null;
  activeTaskId: string | null;
  /** Whether this generation has had its first snapshot. */
  snapshotLoaded: boolean;
  feedback: TaskRunFeedback;
};

/**
 * The Run of the Task shown: its history pages and reading
 * positions, the reads of its process and files, and its commands — the
 * compaction, the resend or discard of a failed message, the edit of a sent
 * one and the retry of a Session close. The App holds the one instance; the
 * snapshot acceptance hub calls the four functions at the end, in its order.
 */
export function useTaskRun(input: TaskRunInput) {
  const { snapshot, activeTask, activeTaskId, snapshotLoaded, feedback } =
    input;
  const { t } = useI18n();
  const client: TaskRunHost = useHostClient();
  const {
    ready: bridgeReady,
    viewSyncFailed,
    unavailable: bridgeUnavailable,
    refresh: refreshSnapshot,
  } = useHostSession();
  // A Task's operations hold `task:<id>`, one at a time
  // whichever feature starts them; the compaction is the Run's. Each Host
  // request goes through `request`: an answer of an older generation ends
  // there, reading no view and showing nothing, while the key is held
  // through the view the command waits for, as before.
  const taskOperation = useHostCommand({ exclusive: true });
  const request = useHostCommand();
  const [inputRetryActions] = useState(() => new Set<string>());
  const [compaction, setCompaction] = useState<{
    taskId: string;
    operationId: string;
    token: FeedbackToken;
    /** It had nothing to do, and the user was told. */
    told: boolean;
  } | null>(null);
  const [taskReadingMemory] = useState(createTaskReadingMemory);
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
  const [historyRequests, setHistoryRequests] = useState<
    Record<string, HistoryGoal>
  >({});
  function retainTaskHistory(taskId: string, runId: string) {
    setHistoryRequests((goals) => {
      const previous = goals[taskId];
      return previous && BigInt(previous.oldestRunId) <= BigInt(runId)
        ? goals
        : { ...goals, [taskId]: { taskId, oldestRunId: runId } };
    });
  }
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
    activeTaskId,
    historyRequests[activeTaskId ?? ""] ?? null,
  );
  const historyCursor = history.beforeRunId;
  const historyLoading =
    history.loading || snapshot.scope.taskId !== activeTaskId;
  const nextHistoryCursor = history.nextBeforeRunId;
  const loadRunTools = useCallback(
    (
      taskId: string,
      runId: string,
      afterOrder: string,
      throughOrder?: string,
    ) => client.tasks.process(taskId, runId, afterOrder, throughOrder),
    [client],
  );
  const loadAttachmentThumbnail = useCallback(
    (target: MediaTarget, options?: FilePreviewLoadOptions) =>
      client.media.thumbnail(target, options),
    [client],
  );
  const loadFilePreview = useCallback(
    (target: FileTarget, options?: FilePreviewLoadOptions) =>
      client.files.preview(target, options),
    [client],
  );
  const loadFileThumbnail = useCallback(
    (target: FileTarget, options?: FilePreviewLoadOptions) =>
      client.media.thumbnail(target, options),
    [client],
  );
  const describeFile = useCallback(
    (target: FileTarget, options?: FilePreviewLoadOptions) =>
      client.files.describe(target, options),
    [client],
  );

  /**
   * Notes an input the user sends to a Task themselves, as it goes: once it
   * reads in the conversation, the conversation shows it and follows. A
   * message that waits in the Task's queue is not noted, so the reader keeps
   * their place now and when its turn starts by itself. One the user asked
   * for `in_place` of the turn that is going starts the next one.
   */
  function noteSentInput(
    taskId: string,
    operationId: string,
    delivery: InputDelivery | "in_place" = "next_run",
  ) {
    const working = taskHasWork(
      snapshotStore.get()?.tasks.find((task) => task.id === taskId),
    );
    if (working && delivery === "next_run") return;
    taskReadingMemory.sent.set(taskId, {
      operationId,
      intoRun: working && delivery !== "in_place",
    });
  }

  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  async function refreshCommittedView() {
    await refreshSnapshot().catch(() => undefined);
  }

  /** The answer is lost, so what was asked for may or may not have happened. */
  function unconfirmedStatus(operation: MessageId, audience: StatusAudience) {
    return attentionStatus("feedback.unconfirmed", audience, {
      values: { operation: t(operation) },
    });
  }

  async function actOnFailedInput(
    taskId: string,
    original: string,
    discard: boolean,
  ) {
    const key = `${taskId}:${original}`;
    if (bridgeUnavailable || inputRetryActions.has(key)) return;
    inputRetryActions.add(key);
    const audience = { scope: "task" as const, taskId };
    const token = feedback.begin(`input-retry:${key}`, audience);
    const operationId = newOperationId();
    if (!discard) noteSentInput(taskId, operationId);
    let current = true;
    try {
      const outcome = await request.run<SendInputResult | boolean>(() =>
        discard
          ? client.tasks.discardInputRetry(taskId, original)
          : client.tasks.retryInput(taskId, original, operationId),
      );
      if (outcome.kind === "stale") {
        current = false;
        return;
      }
      if (outcome.kind === "settled") {
        const result = outcome.value;
        feedback.settle(
          token,
          typeof result === "boolean" || result.outcome === "accepted"
            ? null
            : attentionStatus(mutationReasonMessageId(result.reason), audience),
        );
        return;
      }
      // Not sent: the session became unavailable after the render that
      // asked. What began ends, with nothing to show.
      if (outcome.kind !== "failed") {
        feedback.settle(token, null);
        return;
      }
      const observed = discard
        ? false
        : await client
            .fetchSnapshot({
              taskId: null,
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
      feedback.settle(
        token,
        observed
          ? null
          : unconfirmedStatus(
              discard ? "operation.input_discard" : "operation.input_resend",
              audience,
            ),
      );
    } finally {
      inputRetryActions.delete(key);
      if (current) await refreshSnapshot().catch(() => undefined);
    }
  }
  /**
   * Replaces one earlier message and reruns the conversation from it. The
   * text is that run's own recorded input as the user edited it; Product
   * knows which conversation position it belongs to, so nothing is sent from
   * here but the run it replaces.
   *
   * The messages queued behind it stay in the conversation as stopped,
   * each with its own resend; the draft is never touched (#701).
   */
  async function editRunInput(
    taskId: string,
    runId: string,
    text: string,
    quotes: readonly MessageQuote[],
  ) {
    const key = `input-edit:${taskId}:${runId}`;
    if (bridgeUnavailable || inputRetryActions.has(key)) return false;
    inputRetryActions.add(key);
    const audience = { scope: "task" as const, taskId };
    const token = feedback.begin(key, audience);
    const operationId = newOperationId();
    const securityEpoch = snapshotStore.get()?.securityEpoch;
    // An edit takes the place of its turn; it never waits in the queue.
    taskReadingMemory.sent.set(taskId, { operationId, intoRun: false });
    try {
      const result = await client.tasks.editInput(operationId, taskId, runId, {
        kind: "text",
        text,
        ...(quotes.length ? { quotes: [...quotes] } : {}),
      });
      feedback.settle(
        token,
        result.outcome === "accepted"
          ? null
          : attentionStatus(mutationReasonMessageId(result.reason), audience),
      );
      if (result.outcome !== "accepted") return false;
      // What was written before a credential was recognized is not kept.
      if (snapshotStore.get()?.securityEpoch === securityEpoch)
        taskReadingMemory.edits.set(taskId, {
          operationId,
          runId,
          text,
          quotes,
        });
      return true;
    } catch {
      feedback.settle(
        token,
        unconfirmedStatus("operation.input_edit", audience),
      );
      return false;
    } finally {
      inputRetryActions.delete(key);
      await refreshSnapshot().catch(() => undefined);
    }
  }
  // A recovery keeps its operation id from the moment it is sent until the
  // Host answers for it -- a reply, or a receipt read after a lost one --
  // so asking again after a lost answer or a reconnection names the same
  // operation (#701).
  const unconfirmedRecoveries = useRef(new Map<string, string>());
  /**
   * Retries an ended turn's request, or continues the turn with a message
   * (#701): `text` is the message the user sees, in the interface language,
   * and null for a retry, which has none. The Host decides again whether the
   * turn may be recovered this way, and answers a repeated command with the
   * one recovery it already took. An answer that is lost is reconciled by
   * this operation's receipt, as a lost resend is; nothing is sent again by
   * itself.
   */
  async function recoverRun(
    taskId: string,
    runId: string,
    text: string | null,
  ) {
    const key = `recover:${taskId}:${runId}`;
    if (bridgeUnavailable || inputRetryActions.has(key)) return;
    inputRetryActions.add(key);
    const audience = { scope: "task" as const, taskId };
    const token = feedback.begin(key, audience);
    const recovery =
      text === null
        ? { action: "retry" as const, text }
        : { action: "continue" as const, text };
    const unconfirmed = `${key}:${recovery.action}`;
    const operationId =
      unconfirmedRecoveries.current.get(unconfirmed) ?? newOperationId();
    unconfirmedRecoveries.current.set(unconfirmed, operationId);
    noteSentInput(taskId, operationId);
    let current = true;
    try {
      const outcome = await request.run(() =>
        client.tasks.recover(operationId, taskId, runId, recovery),
      );
      if (outcome.kind === "stale") {
        current = false;
        return;
      }
      if (outcome.kind === "settled") {
        unconfirmedRecoveries.current.delete(unconfirmed);
        feedback.settle(
          token,
          outcome.value.outcome === "accepted"
            ? null
            : attentionStatus(
                mutationReasonMessageId(outcome.value.reason),
                audience,
              ),
        );
        return;
      }
      if (outcome.kind !== "failed") {
        feedback.settle(token, null);
        return;
      }
      const observed = await client
        .fetchSnapshot({
          taskId: null,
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
      if (observed) unconfirmedRecoveries.current.delete(unconfirmed);
      feedback.settle(
        token,
        observed
          ? null
          : unconfirmedStatus(
              text === null ? "operation.run_retry" : "operation.run_continue",
              audience,
            ),
      );
    } finally {
      inputRetryActions.delete(key);
      if (current) await refreshSnapshot().catch(() => undefined);
    }
  }
  /** Deletes a message the user stopped before it started (#701). */
  async function deleteStoppedInput(taskId: string, operationId: string) {
    const key = `input-delete:${taskId}:${operationId}`;
    if (bridgeUnavailable || inputRetryActions.has(key)) return;
    inputRetryActions.add(key);
    const audience = { scope: "task" as const, taskId };
    const token = feedback.begin(key, audience);
    let current = true;
    try {
      const outcome = await request.run(() =>
        client.tasks.deleteInput(taskId, operationId),
      );
      if (outcome.kind === "stale") {
        current = false;
        return;
      }
      feedback.settle(
        token,
        outcome.kind === "failed"
          ? unconfirmedStatus("operation.input_delete", audience)
          : null,
      );
    } finally {
      inputRetryActions.delete(key);
      if (current) await refreshSnapshot().catch(() => undefined);
    }
  }
  /**
   * Lets the execution process start again after its losses paused it. It
   * continues no Task: the next message starts the process.
   */
  async function restartExecution(taskId: string) {
    const key = "execution-restart";
    if (bridgeUnavailable || inputRetryActions.has(key)) return;
    inputRetryActions.add(key);
    const audience = { scope: "task" as const, taskId };
    const token = feedback.begin(key, audience);
    let current = true;
    try {
      const outcome = await request.run(() => client.tasks.restartExecution());
      if (outcome.kind === "stale") {
        current = false;
        return;
      }
      feedback.settle(
        token,
        outcome.kind === "failed"
          ? unconfirmedStatus("operation.execution_restart", audience)
          : outcome.kind === "settled" && outcome.value === "shutting_down"
            ? attentionStatus("execution.restart_shutting_down", audience)
            : null,
      );
    } finally {
      inputRetryActions.delete(key);
      if (current) await refreshSnapshot().catch(() => undefined);
    }
  }
  async function retryFailedSessionClose(taskId: string, bindingEpoch: string) {
    const key = `session-close:${taskId}`;
    if (bridgeUnavailable || inputRetryActions.has(key)) return;
    inputRetryActions.add(key);
    const audience = { scope: "task" as const, taskId };
    const token = feedback.begin(key, audience);
    let current = true;
    try {
      const outcome = await request.run(() =>
        client.tasks.retrySessionClose(taskId, bindingEpoch),
      );
      if (outcome.kind === "stale") {
        current = false;
        return;
      }
      feedback.settle(
        token,
        outcome.kind === "settled"
          ? outcome.value
            ? null
            : attentionStatus("input.session_close_failed", audience)
          : outcome.kind === "failed"
            ? unconfirmedStatus("operation.session_close", audience)
            : // Not sent: what began ends, with nothing to show.
              null,
      );
    } finally {
      if (current) await refreshSnapshot().catch(() => undefined);
      inputRetryActions.delete(key);
    }
  }
  // The Host's answer only names a compaction it took; what came of it is in
  // the views after. The conversation shows every result but one: that there
  // was nothing to do is said here, until the Task works again.
  useEffect(() => {
    if (!compaction || activeTask?.id !== compaction.taskId) return;
    if (compaction.told) {
      if (activeTask.activeOperation === null) return;
    } else {
      const phase = activeTask.compacts.find(
        (compact) => compact.operationId === compaction.operationId,
      )?.phase;
      if (
        phase === undefined ||
        phase === "queued" ||
        phase === "compacting" ||
        phase === "stopping"
      )
        return;
      if (phase === "no_change") {
        feedback.settle(
          compaction.token,
          noticeStatus("compact.no_change", {
            scope: "task",
            taskId: compaction.taskId,
          }),
        );
        setCompaction({ ...compaction, told: true });
        return;
      }
    }
    feedback.settle(compaction.token, null);
    setCompaction(null);
  }, [activeTask, compaction, feedback]);
  async function compactTask() {
    if (
      viewSyncFailed ||
      !bridgeReady ||
      !activeTask ||
      activeTask.compactBlocker !== null
    )
      return;
    const task = activeTask;
    // Held under the Task's key through the view its answer waits for.
    await taskOperation.run(() => sendCompaction(task), {
      key: `task:${task.id}`,
    });
  }
  async function sendCompaction(task: TaskView) {
    const taskId = task.id;
    const token = feedback.begin(`compact:${taskId}`, {
      scope: "task",
      taskId,
    });
    const outcome = await request.run(() =>
      client.tasks.compact(taskId, task.binding.epoch),
    );
    if (outcome.kind === "settled") {
      const result = outcome.value;
      if (!result.accepted) {
        await refreshSnapshot().catch(() => undefined);
        feedback.settle(
          token,
          attentionStatus(mutationReasonMessageId(result.reason), {
            scope: "task",
            taskId,
          }),
        );
        return;
      }
      setCompaction({
        taskId,
        operationId: result.operationId,
        token,
        told: false,
      });
      await refreshCommittedView();
      return;
    }
    if (outcome.kind === "failed") {
      const error = outcome.error;
      if (error instanceof BridgeCommandTimeoutError) {
        feedback.settle(
          token,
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
      feedback.settle(
        token,
        attentionStatus(
          "compact.start_failed",
          { scope: "task", taskId },
          { diagnostic: errorText(error) },
        ),
        snapshot.securityEpoch,
      );
      return;
    }
    // Not sent: what began ends, with nothing to show. An answer of an older
    // generation reads no view and settles nothing: the new generation reset
    // the feedback it began.
    if (outcome.kind !== "stale") feedback.settle(token, null);
  }

  // The acceptance hub's steps of the Run, in the hub's order. Each uses
  // setters and the reading memory only, so it stays the same function.
  /** Before a snapshot is accepted: a new security epoch narrows history. */
  const observeSnapshot = useCallback(
    (previous: AppSnapshot | null, next: AppSnapshot) => {
      if (previous && previous.securityEpoch !== next.securityEpoch)
        setHistoryRequests((goals) =>
          narrowHistoryGoals(goals, taskReadingMemory.reading),
        );
    },
    [taskReadingMemory],
  );
  /** After it is accepted: history is kept only for the Tasks it lists. */
  const acceptSnapshot = useCallback((next: AppSnapshot) => {
    const projectedTaskIds = next.taskIndex.map((task) => task.id);
    setHistoryRequests((goals) => {
      if (Object.keys(goals).every((id) => projectedTaskIds.includes(id)))
        return goals;
      return Object.fromEntries(
        Object.entries(goals).filter(([id]) => projectedTaskIds.includes(id)),
      );
    });
  }, []);
  /**
   * A security epoch: where each Task was read holds no Host content, so it
   * is kept, and only the history it needs is asked for again.
   */
  const securityInvalidated = useCallback(() => {
    taskReadingMemory.edits.clear();
    setHistoryRequests((goals) =>
      narrowHistoryGoals(goals, taskReadingMemory.reading),
    );
  }, [taskReadingMemory]);
  /** A new generation reads every Task from its start again. */
  const startGeneration = useCallback(() => {
    setHistoryRequests({});
    taskReadingMemory.reading.clear();
    taskReadingMemory.sent.clear();
    taskReadingMemory.edits.clear();
    taskReadingMemory.processDisclosure.clear();
    taskReadingMemory.toolDisclosure.clear();
  }, [taskReadingMemory]);

  return {
    memory: taskReadingMemory,
    history: {
      /** The cursor the view scope reads the shown Task's history from. */
      cursor: historyCursor,
      loading: historyLoading,
      /** TaskContent's history: what it shows and asks for. */
      content: {
        available: Boolean(nextHistoryCursor),
        loading: historyLoading,
        onLoad: () => {
          if (nextHistoryCursor && activeTaskId) {
            const goal = earlierHistoryGoal(
              snapshot,
              activeTaskId,
              nextHistoryCursor,
            );
            if (goal)
              setHistoryRequests((current) => ({
                ...current,
                [goal.taskId]: goal,
              }));
          }
        },
        onRequest: (runId: string) => {
          if (activeTaskId) retainTaskHistory(activeTaskId, runId);
        },
        onRelease: releaseTaskHistory,
      },
      /** The Composer's file picker asks for earlier files through it. */
      loadEarlierFiles:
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
          : undefined,
    },
    /** Keeps the shown Task's history loaded down to a Run. */
    retainHistory: retainTaskHistory,
    noteSentInput,
    loadRunTools,
    loadAttachmentThumbnail,
    loadFilePreview,
    loadFileThumbnail,
    describeFile,
    compact: compactTask,
    retryInput: (taskId: string, operationId: string) =>
      void actOnFailedInput(taskId, operationId, false),
    discardInputRetry: (taskId: string, operationId: string) =>
      void actOnFailedInput(taskId, operationId, true),
    editInput: editRunInput,
    retryRun: (taskId: string, runId: string) =>
      void recoverRun(taskId, runId, null),
    continueRun: (taskId: string, runId: string, text: string) =>
      void recoverRun(taskId, runId, text),
    deleteInput: (taskId: string, operationId: string) =>
      void deleteStoppedInput(taskId, operationId),
    restartExecution: (taskId: string) => void restartExecution(taskId),
    retrySessionClose: (taskId: string, bindingEpoch: string) =>
      void retryFailedSessionClose(taskId, bindingEpoch),
    observeSnapshot,
    acceptSnapshot,
    securityInvalidated,
    startGeneration,
  };
}

export type TaskRun = ReturnType<typeof useTaskRun>;
