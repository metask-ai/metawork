import { useCallback, useLayoutEffect, useRef, useState } from "react";
import type {
  ApprovalMode,
  PendingUi,
  TaskView,
  UiResponsePayload,
} from "../../contracts/contracts.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import type { TaskRequests } from "../../services/requests/tasks.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import {
  isStaleHostCommand,
  settledValue,
} from "../../services/react/settled-value.ts";
import {
  attentionStatus,
  type FeedbackToken,
  type ShellStatus,
  type StatusAudience,
} from "../../stores/feedback-state.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import {
  TaskApprovalRequests,
  type ApprovalObservation,
  type ApprovalRequest,
} from "./mode-state.ts";
import {
  uiRequestIdentity,
  uiResponsePhase,
  type UiResponsePhase,
} from "./response-state.ts";
import { useUiResponseStates } from "./useUiResponseStates.ts";

/** The approval requests the feature sends (plan §4.2, a narrow port). */
type ApprovalHost = {
  tasks: Pick<TaskRequests, "setApprovalMode" | "respondUi">;
};
type ApprovalModeResult = Awaited<
  ReturnType<ApprovalHost["tasks"]["setApprovalMode"]>
>;

/**
 * The command bar's operation feedback, as the approvals write it: a mode
 * change begins pending and settles with a rejection, and the change the
 * Host later reports replaces it as a local result. The feedback store's
 * writer, which only the app layer holds (R8), is handed in.
 */
export type ApprovalFeedback = {
  begin(source: string, audience: StatusAudience): FeedbackToken;
  settle(token: FeedbackToken, status: ShellStatus | null): void;
  observeLocal(source: string, status: ShellStatus | null): void;
};

/**
 * The connection's generation now, as the app layer reads it from the Host
 * connection: the generation of the snapshot the store has just accepted.
 */
export type GenerationNow = { readonly current: string };

export type Approvals = {
  /**
   * Whether an approval change holds the Task's other mutations (plan §6):
   * the Host shows one under way, or this Renderer's own request for it has
   * not ended. The other features read approvals through this alone.
   */
  taskMutationPending(task: TaskView | null): boolean;
  /** This Renderer's request to change the Task's approval mode, if any. */
  request(taskId: string): ApprovalRequest | null;
  /** Asks the Host to change the Task's approval mode. */
  setMode(task: TaskView | null, targetMode: ApprovalMode): Promise<void>;
  /** Reads the committed view again for a request left unconfirmed. */
  refreshMode(task: TaskView | null): Promise<void>;
  /** Where this Renderer's answer to the Task's pending request is. */
  responsePhase(taskId: string, pending: PendingUi): UiResponsePhase;
  /** Answers the Task's pending request. */
  respond(task: TaskView | null, payload: UiResponsePayload): Promise<void>;
  /**
   * The snapshot acceptance hub's step for a new generation (plan §7): the
   * generation starts with no request of an older one.
   */
  startGeneration(generation: string): void;
};

/**
 * The approvals of the Tasks: the approval mode change and the answer to a
 * permission request, with what they hold in flight and their feedback.
 * One instance, held by the app layer: its requests outlive the views that
 * show them, and the acceptance of every snapshot observes them.
 */
export function useApprovals(
  feedback: ApprovalFeedback,
  generationNow: GenerationNow,
): Approvals {
  const client: ApprovalHost = useHostClient();
  const { unavailable, refresh } = useHostSession();
  // The mode change, in the generation it was sent in. Without the
  // `refresh` and `feedback` options: an acceptance updates the request
  // before the committed view is awaited, so the snapshot read on the way
  // observes a request already waiting for it; a view that cannot be read
  // after an acceptance asks to synchronize; and only a rejection settles
  // the feedback, which the Host's change, once observed, replaces.
  // Not `exclusive`: the requests allow one change per Task.
  const command = useHostCommand<ApprovalModeResult>();
  // The answer to a permission request, in the generation it was sent in.
  // Without options: an answer's acceptance moves it to waiting for the
  // snapshot before the committed view is awaited, and a failed wait is the
  // connection's to report. Not `exclusive`: each request locks itself.
  const answer = useHostCommand<unknown>();
  const approvalRequestsRef = useRef(new TaskApprovalRequests());
  const [approvalRequests, setApprovalRequests] = useState(
    approvalRequestsRef.current.view(),
  );
  const {
    states: uiResponseStates,
    begin: beginUiResponse,
    accepted: acceptUiResponse,
    failed: failUiResponse,
    observeSnapshot: observeUiResponseSnapshot,
    reset: resetUiResponses,
  } = useUiResponseStates();
  const latest = useRef({ feedback, generationNow });
  useLayoutEffect(() => {
    latest.current = { feedback, generationNow };
  });

  const publishApprovalObservations = useCallback(
    (results: ApprovalObservation[]) => {
      const { observeLocal } = latest.current.feedback;
      for (const result of results) {
        const audience = { scope: "task" as const, taskId: result.taskId };
        if (
          result.outcome === "completed" ||
          (result.outcome === "failed" &&
            snapshotStore.get()?.tasks.find((task) => task.id === result.taskId)
              ?.approvalResult?.outcome === "failed")
        )
          observeLocal(`permission:${result.taskId}`, null);
        else if (result.outcome === "failed" && result.reason)
          observeLocal(
            `permission:${result.taskId}`,
            attentionStatus(
              `permission.change.failure.${result.reason}`,
              audience,
            ),
          );
        else
          observeLocal(
            `permission:${result.taskId}`,
            attentionStatus("permission.change.not_confirmed", audience),
          );
      }
    },
    [],
  );

  // The approvals' steps of snapshot acceptance (plan §7), as a listener of
  // the snapshot store, so they run where the acceptance hub ran them:
  // - synchronously inside the acceptance, before any render, so what they
  //   change renders in the batch of the snapshot that caused it, and a
  //   person's answer on a panel still shown is judged against the snapshot
  //   already accepted (useUiResponseStates.begin);
  // - right after the snapshot is accepted: the store already holds it,
  //   which the observation reads for the Task's own approval result;
  // - after the account's listener (features/account/hooks.ts), which the
  //   app layer subscribes first by calling useAccountCommands before this
  //   hook: both write the command bar, and the later write's announcement
  //   is the one read, as in the hub's order (account feedback, then
  //   approval observation).
  // The answer's observation ran first in the hub, before it narrowed the
  // history and cleared the input history; neither reads or writes what it
  // does, so running it here, at the acceptance, changes nothing.
  // A cleared store changes nothing here: a new generation's requests end
  // in `startGeneration`, from the hub, and a new security epoch keeps both
  // the requests and the answers, as before.
  useLayoutEffect(
    () =>
      snapshotStore.subscribe(() => {
        const accepted = snapshotStore.get();
        if (!accepted) return;
        observeUiResponseSnapshot(accepted);
        publishApprovalObservations(
          approvalRequestsRef.current.observe(
            accepted,
            latest.current.generationNow.current,
          ),
        );
        setApprovalRequests(approvalRequestsRef.current.view());
      }),
    [observeUiResponseSnapshot, publishApprovalObservations],
  );

  const startGeneration = useCallback(
    (generation: string) => {
      approvalRequestsRef.current.reset(generation);
      setApprovalRequests({});
      resetUiResponses();
    },
    [resetUiResponses],
  );

  async function setTaskApprovalMode(
    task: TaskView | null,
    targetMode: ApprovalMode,
  ) {
    if (!task || unavailable) return;
    const { feedback } = latest.current;
    const requests = approvalRequestsRef.current;
    const intent = requests.begin(task, targetMode);
    if (!intent) return;
    const feedbackToken = feedback.begin(`permission:${task.id}`, {
      scope: "task",
      taskId: task.id,
    });
    setApprovalRequests(requests.view());
    try {
      // Busy and unavailable do not occur: the instance is not exclusive,
      // and the session was available above.
      const result = await settledValue(
        command.run(() =>
          client.tasks.setApprovalMode(
            intent.taskId,
            targetMode,
            intent.bindingEpoch,
            intent.revision,
          ),
        ),
      );
      if (!requests.current(intent)) return;
      if (result.accepted) requests.accept(intent, result.approvalRevision);
      else {
        requests.reject(intent);
        feedback.settle(
          feedbackToken,
          attentionStatus(`permission.change.rejection.${result.reason}`, {
            scope: "task",
            taskId: intent.taskId,
          }),
        );
      }
      setApprovalRequests(requests.view());
      await refresh();
    } catch (error) {
      // An older generation's result: the new one started with no request
      // (startGeneration), and nothing of this one is shown.
      if (isStaleHostCommand(error) || !requests.current(intent)) return;
      requests.requireSync(intent);
      setApprovalRequests(requests.view());
      // A lost response is not a rejection. Refresh only; never replay the intent.
      await refresh().catch(() => undefined);
    }
  }

  async function refreshTaskApprovalMode(task: TaskView | null) {
    const taskId = task?.id;
    if (!taskId || unavailable) return;
    const intent = approvalRequestsRef.current.view()[taskId]?.intent;
    try {
      await refresh();
      const observed = snapshotStore
        .get()
        ?.tasks.find((task) => task.id === taskId);
      if (intent && observed && !observed.approvalChange) {
        const result = approvalRequestsRef.current.unconfirmed(intent);
        if (result) publishApprovalObservations([result]);
        setApprovalRequests(approvalRequestsRef.current.view());
      }
    } catch {
      /* The connection owns failed observation. */
    }
  }

  async function respondUi(task: TaskView | null, payload: UiResponsePayload) {
    const pending = task?.pendingUi;
    if (unavailable || !task || !pending) return;
    const identity = uiRequestIdentity(task.id, pending);
    if (!beginUiResponse(identity)) return;
    try {
      await settledValue(
        answer.run(() =>
          client.tasks.respondUi(
            task.id,
            pending.runId,
            pending.requestId,
            payload,
          ),
        ),
      );
    } catch (error) {
      // An older generation's result: the new one started with no answer
      // (startGeneration), and the Host's state decides what can be answered.
      if (isStaleHostCommand(error)) return;
      failUiResponse(identity);
      await refresh().catch(() => undefined);
      return;
    }
    acceptUiResponse(identity);
    // The Host result is already committed. A failed follow-up refresh is
    // published by the connection owner, never reported as a failed operation.
    await refresh().catch(() => undefined);
  }

  return {
    taskMutationPending: (task) =>
      Boolean(task && (task.approvalChange || approvalRequests[task.id])),
    request: (taskId) => approvalRequests[taskId] ?? null,
    setMode: setTaskApprovalMode,
    refreshMode: refreshTaskApprovalMode,
    responsePhase: (taskId, pending) =>
      uiResponsePhase(uiResponseStates, uiRequestIdentity(taskId, pending)),
    respond: respondUi,
    startGeneration,
  };
}
