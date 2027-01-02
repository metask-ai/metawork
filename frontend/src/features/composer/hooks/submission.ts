import { useEffect, useMemo, useRef, useState, type RefObject } from "react";
import type {
  AppSnapshot,
  ApprovalMode,
  InputDelivery,
  InputSizeLimit,
  NewTaskModelSelectionIntent,
  SendInputReason,
  TaskCreateReason,
  TaskRunInput,
  TaskView,
  WorkspaceView,
} from "../../../contracts/contracts.ts";
import {
  BridgeCommandTimeoutError,
  type BridgeClient,
} from "../../../services/client.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";
import { navigationStore } from "../../../stores/navigation.ts";
import { useStore } from "../../../stores/react/use-store.ts";
import { snapshotStore } from "../../../stores/snapshot.ts";
import { taskHasWork } from "../../../stores/selectors.ts";
import { selectableTask } from "../../../stores/task-visibility.ts";
import {
  draftWithoutAttachments,
  emptyComposerDraft,
  runInputSkill,
  type ComposerDraft,
} from "../slash.ts";
import {
  maxLocalTaskSubmissions,
  TaskSubmissionSession,
  taskHasSubmission,
} from "../submitTaskInstruction.ts";
import {
  TaskStopFeedbackController,
  type TaskStopFeedback,
} from "../task-stop-feedback.ts";
import { placeLocalSubmissions } from "../message-queue.ts";
import type { DraftAudience } from "./attachments.ts";
import type { ComposerDrafts } from "./drafts.ts";
import { newComposerOperationId } from "../drafts.ts";

/** The Host requests the submission sends itself. */
type SubmissionHost = {
  tasks: Pick<BridgeClient["tasks"], "create" | "sendInput" | "stop">;
} & Pick<BridgeClient, "fetchSnapshot">;

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * Where a sent message reads in its Task until the Host projects it: the
 * Run's reading order (features/tasks), taken when it is sent.
 */
export type LocalSubmissionAnchor = {
  anchorRunId: string | null;
  afterOutputCount: number;
  afterPresentationOrder: string;
  sequence: number;
};

/**
 * A message the Composer sent, kept until the Host projects it: its draft,
 * which a rejected one gives back, and what became of it.
 */
export type LocalTaskSubmission = {
  anchor: LocalSubmissionAnchor;
  operationId: string;
  taskId: string | null;
  scope: string;
  generation: string;
  draft: ComposerDraft;
  state: "submitting" | "accepted" | "unknown" | "failed" | "cancelled";
  reason?: TaskCreateReason | SendInputReason;
  blockingTaskId?: string;
  reusableDraft?: boolean;
  inputSize?: InputSizeLimit;
  /**
   * The request it was sent with, kept once the Host refused it or its
   * answer was lost: a resend reuses it as it is, without the Composer
   * (#701).
   */
  request?: SubmissionSend;
};

/**
 * Refusals a resend of the same request meets again: it carries the
 * choices, catalog and content the Host turned down.
 */
const refusalsARepeatMeets: ReadonlySet<string> = new Set([
  "handoff_changed",
  "model_selection_changed",
  "workspace_changed",
  "stale_catalog",
  "skill_not_found",
  "invalid_skill_arguments",
  "missing_instruction",
  "invalid_input",
  "unsupported_input",
  "unsupported_attachment",
  "combined_input_too_large",
]);

/**
 * Whether a local message may be sent again from its own record (#701): it
 * did not run, on this connection, for a reason the same request can get
 * past, and what it names is still held. A refused one keeps its files
 * unless they were taken back; one whose lost answer the Host's receipt
 * resolved as not executed holds no files any more, so only its text or
 * Skill goes again. A result that is unknown waits for its receipt, and a
 * creation whose outcome is unknown is never made again: such a record
 * never reads failed.
 */
export function localResendAvailable(
  entry: LocalTaskSubmission,
  generation: string,
) {
  if (
    entry.state !== "failed" ||
    entry.request === undefined ||
    entry.generation !== generation ||
    entry.inputSize !== undefined ||
    (entry.reason !== undefined && refusalsARepeatMeets.has(entry.reason))
  )
    return false;
  if (entry.reusableDraft === true)
    // Files taken back from a refused draft are no longer held.
    return !(
      "attachmentsReloadRequired" in entry.draft &&
      entry.draft.attachmentsReloadRequired
    );
  return entry.taskId !== null && entry.request.input.kind !== "multimodal";
}

function pendingSubmission(entry: LocalTaskSubmission) {
  return (
    entry.state === "submitting" ||
    entry.state === "accepted" ||
    entry.state === "unknown"
  );
}

/**
 * The submission sessions of the Composer's scopes, by `generation:scope`,
 * and the instance of each new task draft's scope: it grows when a creation
 * is let go, so the next send starts a new scope. The drafts' scope reads
 * the instance, so `useComposerDrafts` holds these.
 */
export function useSubmissionSessions() {
  const sessions = useRef(new Map<string, TaskSubmissionSession>());
  const instances = useRef(new Map<string, number>());
  function release(key: string) {
    const [, kind, projectKey] = key.split(":");
    if (kind !== "new-task" || !projectKey) return;
    sessions.current.delete(key);
    instances.current.set(
      projectKey,
      (instances.current.get(projectKey) ?? 0) + 1,
    );
  }
  return {
    sessions,
    /** Lets go of a new task's creation: its draft starts a new scope. */
    release,
    instance: (draftId: string) => instances.current.get(draftId) ?? 0,
  };
}

/** Where the submission takes the person (app/navigation.ts). */
export type ComposerNavigation = {
  /** Opens the Task once a committed view lists it. */
  selectTaskWhenListed(taskId: string): void;
  /** Whether `taskId` is the Task waiting to open. */
  taskPending(taskId: string): boolean;
  /** Shows the workbench. */
  showWorkbench(): void;
};

export type ComposerSubmissionInput = {
  /** The snapshot the App renders. */
  snapshot: AppSnapshot;
  activeTask: TaskView | null;
  activeTaskId: string | null;
  newTaskDraftActive: boolean;
  drafts: ComposerDrafts;
  /** The connection's generation now, for the continuations after an await. */
  generationNow: { readonly current: string };
  /** The Composer's text box, which a message put back focuses. */
  textarea: RefObject<HTMLTextAreaElement | null>;
  /** Who is looking at the draft (hooks/attachments.ts). */
  audience: RefObject<DraftAudience>;
  /** The new task draft's choices a created Task took: they start over. */
  clearNewTaskChoices(): void;
  navigation: ComposerNavigation;
  /** The Run's: where a message sent now reads in `task` (features/tasks). */
  readingAnchor(task: TaskView | null, sequence: number): LocalSubmissionAnchor;
  /** The Run's: keeps a Task's history back to `runId` (features/tasks). */
  retainHistory(taskId: string, runId: string): void;
  /** The Run's: notes a message the user sends to a Task (features/tasks). */
  noteSentInput(
    taskId: string,
    operationId: string,
    delivery: InputDelivery,
  ): void;
};

/** One message for `send`, after its draft was admitted. */
export type SubmissionSend = {
  scope: string;
  generation: string;
  operationId: string;
  /** The new task draft's slot it was sent from, if any. */
  draftId: string | null;
  taskId: string | null;
  submitted: ComposerDraft;
  input: TaskRunInput;
  /** Wait for the next Run, or be inserted into the one in flight. */
  delivery: InputDelivery;
  /** What a new task's creation takes, for its first message. */
  workspace: WorkspaceView | undefined;
  intent: NewTaskModelSelectionIntent | null;
  approvalMode: ApprovalMode;
  /** Gives the rejected drafts' attachments back to the Host. */
  releaseRejectedDraftAttachments(
    entries: readonly LocalTaskSubmission[],
    generation: string,
  ): Promise<unknown>;
};

/**
 * The Composer's submission engine: the sessions that send a
 * draft, creating its Task first if it is a new task's; the local record of
 * each message until the Host projects it, and its reconciliation; the stop
 * and its feedback; the draft kept for a Task being created. The App's
 * snapshot acceptance hub calls its steps in place.
 */
export function useComposerSubmission(input: ComposerSubmissionInput) {
  const { snapshot, activeTask, activeTaskId, newTaskDraftActive } = input;
  const {
    taskDrafts,
    newTaskDrafts,
    newTaskDraftId,
    composerDraftRef,
    composerDraftScope,
    composerDraftScopeRef,
    submissionSessions: {
      sessions: submissionSessions,
      release: releaseNewTaskSubmission,
    },
  } = input.drafts;
  const client: SubmissionHost = useHostClient();
  const {
    generation: bridgeGeneration,
    unavailable: bridgeUnavailable,
    isTaskIsolated,
    refresh: refreshSnapshot,
  } = useHostSession();
  const {
    place: { route, settingsOpen, searchOpen },
  } = useStore(navigationStore);
  const bridgeGenerationRef = input.generationNow;
  const attachmentAudience = input.audience;
  const navigation = input.navigation;
  const activeTaskIdRef = useRef<string | null>(null);
  activeTaskIdRef.current = activeTaskId;
  const [stopFeedback, setStopFeedback] = useState<TaskStopFeedback[]>([]);
  const stopFeedbackController = useRef(
    new TaskStopFeedbackController(setStopFeedback),
  );
  const [cancelPending, setCancelPending] = useState<Record<string, true>>({});
  const pendingTaskDraftSource = useRef<{
    taskId: string;
    draftId: string;
    generation: string;
  } | null>(null);
  const pendingTaskDraftRetention = useRef(new Set<string>());
  // The Tasks with a stop in flight, one at a time each (the Run's own).
  const cancelPendingTasks = useRef(new Set<string>());

  const localSubmissionSequence = useRef(0);
  const [localSubmissions, setLocalSubmissions] = useState<
    LocalTaskSubmission[]
  >([]);
  const localSubmissionsRef = useRef(localSubmissions);
  localSubmissionsRef.current = localSubmissions;
  const submissionReconciliation = useRef<{
    running: boolean;
    pending: { snapshot: AppSnapshot; generation: string } | null;
    attempted: Map<string, string>;
    confirmed: Map<string, string>;
  }>({
    running: false,
    pending: null,
    attempted: new Map(),
    confirmed: new Map(),
  });
  function reconcileSubmissionProjection(
    next: AppSnapshot,
    generation: string,
  ) {
    const queue = submissionReconciliation.current;
    queue.pending = { snapshot: next, generation };
    if (queue.running) return;
    queue.running = true;
    void (async () => {
      try {
        while (queue.pending) {
          const request = queue.pending;
          queue.pending = null;
          const pending = localSubmissionsRef.current;
          const ids = new Set(
            pending.flatMap((entry) =>
              entry.taskId &&
              !taskHasSubmission(
                request.snapshot.tasks.find((task) => task.id === entry.taskId),
                entry.operationId,
              ) &&
              request.snapshot.receipts.some(
                (r) =>
                  r.observed &&
                  r.taskId === entry.taskId &&
                  r.operationId === entry.operationId,
              )
                ? [entry.taskId]
                : [],
            ),
          );
          for (const id of queue.attempted.keys())
            if (!pending.some((entry) => entry.taskId === id))
              queue.attempted.delete(id);
          for (const id of queue.confirmed.keys())
            if (!pending.some((entry) => entry.operationId === id))
              queue.confirmed.delete(id);
          // An unknown result owns a local record until the Host answers it,
          // and the answer has both directions: observed proves receipt, its
          // absence proves the submission reached neither the waiting queue
          // nor this Task's execution history.
          const unanswered = new Map<string, string[]>();
          for (const entry of pending) {
            if (
              !entry.taskId ||
              entry.state !== "unknown" ||
              taskHasSubmission(
                request.snapshot.tasks.find((task) => task.id === entry.taskId),
                entry.operationId,
              ) ||
              request.snapshot.receipts.some(
                (r) =>
                  r.observed &&
                  r.taskId === entry.taskId &&
                  r.operationId === entry.operationId,
              )
            )
              continue;
            const key = `${request.generation}:${request.snapshot.securityEpoch}:${request.snapshot.revision}`;
            if (queue.confirmed.get(entry.operationId) === key) continue;
            queue.confirmed.set(entry.operationId, key);
            const queries = unanswered.get(entry.taskId);
            if (queries) queries.push(entry.operationId);
            else unanswered.set(entry.taskId, [entry.operationId]);
          }
          for (const [taskId, operationIds] of unanswered) {
            // One read at a time, at most one per submission/revision. The read
            // is issued while the record already reads unknown, so the Host
            // receives it after the submission whose reply was lost: a negative
            // answer here can never be a reply from before that loss.
            const answer = await client
              .fetchSnapshot({
                // Receipt identity is independent of the selected Task page.
                taskId: null,
                beforeRunId: null,
                runLimit: 1,
                management: "none",
                search: false,
                searchQuery: "",
                searchCursor: null,
                receipts: operationIds.map((operationId) => ({
                  taskId,
                  operationId,
                })),
              })
              .catch(() => null);
            if (
              !answer ||
              bridgeGenerationRef.current !== request.generation ||
              answer.securityEpoch !== request.snapshot.securityEpoch ||
              answer.securityEpoch !== snapshotStore.get()?.securityEpoch ||
              answer.historyEpoch !== request.snapshot.historyEpoch ||
              answer.historyEpoch !== snapshotStore.get()?.historyEpoch
            )
              continue;
            const unexecuted = new Set(
              operationIds.filter((operationId) =>
                answer.receipts.some(
                  (r) =>
                    !r.observed &&
                    r.taskId === taskId &&
                    r.operationId === operationId,
                ),
              ),
            );
            if (unexecuted.size === 0) continue;
            setLocalSubmissions((entries) =>
              entries.map((entry) =>
                entry.taskId === taskId &&
                entry.state === "unknown" &&
                unexecuted.has(entry.operationId)
                  ? { ...entry, state: "failed" as const }
                  : entry,
              ),
            );
          }
          for (const taskId of ids) {
            // Receipts are independent of detail. A different selected Task
            // must not restart reads of an isolated Task's history.
            if (
              isTaskIsolated(taskId) ||
              (activeTaskIdRef.current === taskId &&
                request.snapshot.scope.taskId !== taskId)
            )
              continue;
            const key = `${request.generation}:${request.snapshot.securityEpoch}:${request.snapshot.revision}`;
            if (queue.attempted.get(taskId) === key) continue;
            queue.attempted.set(taskId, key);
            let beforeRunId: string | null = null;
            const matched = new Set<string>();
            let oldestMatchedRun: string | null = null;
            try {
              // One read at a time, at most four bounded pages per Task/revision.
              for (let page = 0; page < 4; page++) {
                if (bridgeGenerationRef.current !== request.generation) break;
                const canonical = await client.fetchSnapshot({
                  taskId,
                  beforeRunId,
                  runLimit: 4,
                  management: "none",
                  search: false,
                  searchQuery: "",
                  searchCursor: null,
                  receipts: [],
                });
                if (
                  isTaskIsolated(taskId) ||
                  bridgeGenerationRef.current !== request.generation ||
                  canonical.securityEpoch !== request.snapshot.securityEpoch ||
                  canonical.securityEpoch !==
                    snapshotStore.get()?.securityEpoch ||
                  canonical.historyEpoch !== request.snapshot.historyEpoch ||
                  canonical.historyEpoch !== snapshotStore.get()?.historyEpoch
                )
                  break;
                const task = canonical.tasks.find((item) => item.id === taskId);
                if (!task) break;
                const visible = {
                  ...task,
                  runs: [...(canonical.historyPage?.runs ?? []), ...task.runs],
                };
                for (const entry of pending)
                  if (
                    entry.taskId === taskId &&
                    taskHasSubmission(visible, entry.operationId)
                  ) {
                    matched.add(entry.operationId);
                    const source = visible.runs.find(
                      (run) =>
                        run.submission?.operationId === entry.operationId ||
                        run.additionalInputs.some(
                          (input) => input.operationId === entry.operationId,
                        ),
                    );
                    if (
                      source &&
                      (!oldestMatchedRun ||
                        BigInt(source.id) < BigInt(oldestMatchedRun))
                    )
                      oldestMatchedRun = source.id;
                  }
                if (
                  pending
                    .filter((entry) => entry.taskId === taskId)
                    .every((entry) => matched.has(entry.operationId))
                )
                  break;
                const cursor =
                  canonical.historyPage?.nextBeforeRunId ??
                  canonical.taskPage?.nextBeforeRunId ??
                  null;
                if (!cursor || cursor === beforeRunId) break;
                beforeRunId = cursor;
              }
              if (
                matched.size &&
                !isTaskIsolated(taskId) &&
                bridgeGenerationRef.current === request.generation &&
                snapshotStore.get()?.securityEpoch ===
                  request.snapshot.securityEpoch &&
                snapshotStore.get()?.historyEpoch ===
                  request.snapshot.historyEpoch
              ) {
                if (activeTaskIdRef.current === taskId) {
                  if (oldestMatchedRun)
                    input.retainHistory(taskId, oldestMatchedRun);
                  void refreshSnapshot().catch(() => undefined);
                }
                setLocalSubmissions((entries) =>
                  entries.filter(
                    (entry) =>
                      entry.taskId !== taskId ||
                      !matched.has(entry.operationId) ||
                      (activeTaskIdRef.current === taskId &&
                        !taskHasSubmission(
                          snapshotStore
                            .get()
                            ?.tasks.find((task) => task.id === taskId),
                          entry.operationId,
                        )),
                  ),
                );
              }
            } catch {
              // A failed adjunct read leaves the only display copy intact.
            }
          }
        }
      } finally {
        queue.running = false;
      }
    })();
  }
  useEffect(() => {
    stopFeedbackController.current.observe(snapshot);
  }, [snapshot]);
  // Storage capacity spans Tasks. Stop belongs to the current Task or
  // the exact draft instance that is still acquiring its Task identity.
  const localSubmissionCount = localSubmissions.filter(
    (entry) =>
      !entry.reusableDraft &&
      (entry.scope !== composerDraftScope || pendingSubmission(entry)),
  ).length;
  function pendingHere(entry: LocalTaskSubmission) {
    return (
      entry.generation === bridgeGeneration &&
      pendingSubmission(entry) &&
      (newTaskDraftActive
        ? entry.scope === composerDraftScope
        : entry.taskId === activeTask?.id)
    );
  }
  const currentSubmissionPending = localSubmissions.some(pendingHere);
  const draftSubmissionSession = submissionSessions.current.get(
    `${bridgeGenerationRef.current}:${composerDraftScope}`,
  );
  const taskIdentityPending =
    newTaskDraftActive &&
    Boolean(draftSubmissionSession && !draftSubmissionSession.creationUnknown);
  useEffect(() => {
    const id = draftSubmissionSession?.targetTaskId;
    if (
      !newTaskDraftActive ||
      !newTaskDraftId ||
      !id ||
      settingsOpen ||
      searchOpen ||
      route !== "workbench" ||
      navigation.taskPending(id)
    )
      return;
    navigation.selectTaskWhenListed(id);
    pendingTaskDraftSource.current = {
      taskId: id,
      draftId: newTaskDraftId,
      generation: bridgeGenerationRef.current,
    };
    void refreshSnapshot().catch(() => undefined);
  }, [
    draftSubmissionSession?.targetTaskId,
    newTaskDraftActive,
    newTaskDraftId,
    settingsOpen,
    searchOpen,
    route,
    refreshSnapshot,
  ]);
  // A record that turns unknown owns its own reconciliation: the snapshot that
  // reveals it may already have been read, and an idle Host publishes no other.
  useEffect(() => {
    const snapshot = snapshotStore.get();
    if (snapshot) reconcileSubmissionProjection(snapshot, bridgeGeneration);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [localSubmissions, bridgeGeneration]);
  useEffect(() => {
    if (!activeTaskId || newTaskDraftActive) return;
    for (const [key, session] of submissionSessions.current) {
      if (!key.includes(":new-task:") || session.targetTaskId !== activeTaskId)
        continue;
      releaseNewTaskSubmission(key);
    }
  }, [activeTaskId, newTaskDraftActive]);

  /** The acceptance hub's step on a new connection. */
  function startGeneration() {
    stopFeedbackController.current.reset();
    submissionSessions.current.clear();
    setLocalSubmissions((entries) =>
      entries.map((entry) =>
        entry.state === "submitting" || entry.state === "accepted"
          ? { ...entry, state: "unknown" }
          : entry,
      ),
    );
    cancelPendingTasks.current.clear();
    setCancelPending({});
  }
  /** The acceptance hub's step when the security epoch is invalidated. */
  function securityInvalidated() {
    stopFeedbackController.current.clearDiagnostics();
  }
  /**
   * The acceptance hub's step after the snapshot store took `next`: the
   * records the snapshot projects go, those with a receipt are accepted, and
   * the rest are reconciled.
   */
  function acceptSnapshot(next: AppSnapshot, generation: string) {
    setLocalSubmissions((entries) =>
      entries.flatMap((entry) => {
        if (
          taskHasSubmission(
            next.tasks.find((task) => task.id === entry.taskId),
            entry.operationId,
          )
        )
          return [];
        const observed = next.receipts.some(
          (receipt) =>
            receipt.taskId === entry.taskId &&
            receipt.operationId === entry.operationId &&
            receipt.observed,
        );
        return [
          {
            ...entry,
            state:
              observed &&
              (entry.state === "unknown" || entry.state === "submitting")
                ? ("accepted" as const)
                : entry.state,
          },
        ];
      }),
    );
    reconcileSubmissionProjection(next, generation);
  }
  /** The Tasks being created whose drafts the hub must keep until listed. */
  function retainedTaskIds() {
    return [...pendingTaskDraftRetention.current];
  }
  /**
   * The acceptance hub's step once the drafts were pruned for `next`: the
   * Tasks it lists keep their drafts by themselves, and a session whose Task
   * cannot be selected any more is let go.
   */
  function snapshotListed(next: AppSnapshot, projectedTaskIds: string[]) {
    for (const taskId of projectedTaskIds)
      pendingTaskDraftRetention.current.delete(taskId);
    for (const [key, session] of submissionSessions.current) {
      const taskId = session.targetTaskId;
      if (
        taskId &&
        !selectableTask(next, taskId) &&
        !pendingTaskDraftRetention.current.has(taskId)
      )
        releaseNewTaskSubmission(key);
    }
  }
  /**
   * The acceptance hub's step as the Task waiting to open opens: the draft
   * kept for it moves to it first (navigation's `openListedTask`).
   */
  function takeDraftFor(taskId: string) {
    const source = pendingTaskDraftSource.current;
    if (source?.taskId !== taskId) return;
    const draft = newTaskDrafts.currentDraft(source.draftId);
    if (draft && source.generation === bridgeGenerationRef.current) {
      taskDrafts.setDraft(taskId, draft);
      newTaskDrafts.clearDraft(source.draftId);
    }
    pendingTaskDraftSource.current = null;
  }
  /** The draft in `draftId` goes to `taskId` once that Task opens. */
  function keepDraftFor(taskId: string, draftId: string) {
    pendingTaskDraftSource.current = {
      taskId,
      draftId,
      generation: bridgeGenerationRef.current,
    };
  }
  /** No draft waits for a Task to open any more. */
  function forgetDraftSource() {
    pendingTaskDraftSource.current = null;
  }
  /** The drafts of `taskId` are kept until a snapshot lists it. */
  function retainTask(taskId: string) {
    pendingTaskDraftRetention.current.add(taskId);
  }

  /**
   * Stops `taskId`. Its queued messages stay in the conversation as
   * stopped, each with its own resend and delete; the draft is untouched
   * (#701).
   */
  async function stopTask(taskId: string) {
    await client.tasks.stop(taskId);
  }

  async function send(request: SubmissionSend) {
    return deliver(request, true);
  }

  /**
   * Sends one message. From the Composer it takes the draft the message was
   * written in; a resend from a message's own record leaves every draft and
   * the focus as they are.
   */
  async function deliver(request: SubmissionSend, fromComposer: boolean) {
    const {
      scope,
      generation,
      operationId,
      draftId,
      taskId,
      submitted,
      input: runInput,
      workspace: composerWorkspace,
      intent,
      approvalMode: newTaskApprovalMode,
    } = request;
    const key = `${generation}:${scope}`;
    const audience = attachmentAudience.current;
    let session = submissionSessions.current.get(key);
    if (!session) {
      if (!taskId && !intent) return;
      session = new TaskSubmissionSession({
        taskId,
        current: () => bridgeGenerationRef.current === generation,
        send: (id, target, value, delivery) =>
          client.tasks.sendInput(id, target, value, delivery),
        stop: stopTask,
        create: () =>
          client.tasks.create(
            composerWorkspace
              ? {
                  kind: "manual",
                  workspaceId: composerWorkspace.id,
                  expectedWorkspaceEpoch: composerWorkspace.epoch,
                  ensureProjectEntry: true,
                }
              : { kind: "automatic" },
            intent!,
            runInputSkill(runInput)?.catalogRevision ?? null,
            runInputSkill(runInput)?.selectionRevision ?? null,
            newTaskApprovalMode,
            null,
          ),
        onCreated: (id) => {
          pendingTaskDraftRetention.current.add(id);
          if (
            composerDraftScopeRef.current !== scope ||
            attachmentAudience.current.route !== audience.route ||
            attachmentAudience.current.settingsOpen !== audience.settingsOpen ||
            attachmentAudience.current.searchOpen !== audience.searchOpen ||
            submissionSessions.current.get(key) !== session
          )
            return;
          input.clearNewTaskChoices();
          navigation.selectTaskWhenListed(id);
          if (draftId)
            pendingTaskDraftSource.current = {
              taskId: id,
              draftId,
              generation,
            };
        },
      });
      submissionSessions.current.set(key, session);
    }
    // The submission owns this draft now. Responses never clear a later
    // draft. The Host keeps the text until the submission is accepted.
    if (fromComposer) {
      if (draftId) newTaskDrafts.holdSubmitted(draftId);
      else if (taskId) taskDrafts.holdSubmitted(taskId);
      composerDraftRef.current = emptyComposerDraft();
    }
    const anchor = input.readingAnchor(
      snapshotStore.get()?.tasks.find((task) => task.id === taskId) ?? null,
      ++localSubmissionSequence.current,
    );
    if (taskId) input.noteSentInput(taskId, operationId, request.delivery);
    const retained = localSubmissionsRef.current.filter(
      (entry) => entry.reusableDraft,
    );
    const retired = retained.slice(
      0,
      Math.max(0, retained.length - maxLocalTaskSubmissions + 1),
    );
    const retiredIds = new Set(retired.map((entry) => entry.operationId));
    setLocalSubmissions((entries) => [
      ...entries.filter(
        (entry) =>
          !retiredIds.has(entry.operationId) &&
          (entry.scope !== scope ||
            entry.reusableDraft ||
            entry.state === "submitting" ||
            entry.state === "accepted" ||
            entry.state === "unknown"),
      ),
      {
        operationId,
        taskId,
        scope,
        generation,
        draft: submitted,
        anchor,
        state: "submitting",
      },
    ]);
    void request.releaseRejectedDraftAttachments(retired, generation);
    const result = await session.submit(
      operationId,
      runInput,
      (target) => {
        setLocalSubmissions((entries) =>
          entries.map((entry) =>
            entry.operationId === operationId
              ? { ...entry, taskId: target }
              : entry,
          ),
        );
      },
      () => {
        setLocalSubmissions((entries) =>
          entries.map((entry) =>
            entry.operationId === operationId
              ? { ...entry, state: "cancelled" }
              : entry,
          ),
        );
      },
      request.delivery,
    );
    if (fromComposer) {
      if (draftId)
        newTaskDrafts.releaseSubmitted(draftId, result.kind === "accepted");
      else if (taskId)
        taskDrafts.releaseSubmitted(taskId, result.kind === "accepted");
    }
    if (bridgeGenerationRef.current !== generation) return;
    const reusableDraft =
      result.kind === "create_rejected" || result.kind === "rejected";
    if (
      result.kind === "create_rejected" &&
      session.canReleaseAfterCreationRejection &&
      submissionSessions.current.get(key) === session
    )
      submissionSessions.current.delete(key);
    const state =
      result.kind === "accepted"
        ? "accepted"
        : result.kind === "cancelled"
          ? "cancelled"
          : result.kind === "unknown"
            ? "unknown"
            : "failed";
    setLocalSubmissions((entries) =>
      entries.map((entry) =>
        entry.operationId === operationId
          ? {
              ...entry,
              state,
              reusableDraft,
              inputSize:
                result.kind === "rejected" ? result.inputSize : undefined,
              reason: "reason" in result ? result.reason : undefined,
              blockingTaskId:
                "blockingTaskId" in result ? result.blockingTaskId : undefined,
              request:
                reusableDraft || result.kind === "unknown"
                  ? {
                      ...request,
                      // A created Task is where a resend goes.
                      taskId:
                        "taskId" in result && result.taskId
                          ? result.taskId
                          : request.taskId,
                    }
                  : undefined,
            }
          : entry,
      ),
    );
    await refreshSnapshot().catch(() => undefined);
  }

  /**
   * Sends a refused message again from its own record (#701): a new
   * operation with the input and files it holds, to its Task or, after a
   * definite refusal to create one, a creation of its own. Nothing goes
   * through the Composer.
   */
  async function resendLocalSubmission(entry: LocalTaskSubmission) {
    const generation = bridgeGenerationRef.current;
    if (!localResendAvailable(entry, generation)) return;
    const request = entry.request!;
    // Its files move to the new send.
    setLocalSubmissions((items) =>
      items.filter((item) => item.operationId !== entry.operationId),
    );
    await deliver(
      {
        ...request,
        // The Task it reached; a refused creation is made again.
        taskId: entry.taskId ?? request.taskId,
        operationId: newComposerOperationId(),
        delivery: "next_run",
      },
      false,
    );
  }

  /**
   * Removes a message the Host never took, and gives back the files a
   * refused one still holds.
   */
  function deleteLocalSubmission(entry: LocalTaskSubmission) {
    if (entry.state !== "failed" && entry.state !== "cancelled") return;
    setLocalSubmissions((items) =>
      items.filter((item) => item.operationId !== entry.operationId),
    );
    if (entry.request && entry.reusableDraft)
      void entry.request.releaseRejectedDraftAttachments(
        [entry],
        entry.generation,
      );
  }

  function setCancelPendingForTask(taskId: string, pending: boolean) {
    if (pending) cancelPendingTasks.current.add(taskId);
    else cancelPendingTasks.current.delete(taskId);
    setCancelPending((current) => {
      const next = { ...current };
      if (pending) next[taskId] = true;
      else delete next[taskId];
      return next;
    });
  }
  async function cancelRun() {
    if (
      bridgeUnavailable ||
      bridgeGenerationRef.current !== bridgeGeneration ||
      composerDraftScopeRef.current !== composerDraftScope
    )
      return;
    const taskId = !newTaskDraftActive ? activeTask?.id : undefined;
    const scope = composerDraftScope;
    const generation = bridgeGenerationRef.current;
    const diagnosticSecurityEpoch = snapshot.securityEpoch;
    const controller = stopFeedbackController.current;
    if (controller.pending(scope, taskId ? activeTask : null)) return;
    const session = submissionSessions.current.get(`${generation}:${scope}`);
    const latest = snapshotStore.get();
    if (
      !latest ||
      latest.securityEpoch !== snapshot.securityEpoch ||
      latest.historyEpoch !== snapshot.historyEpoch
    )
      return;
    const currentTask = latest.tasks.find((task) => task.id === taskId) ?? null;
    if (newTaskDraftActive) {
      if (
        !session ||
        (session.targetTaskId && isTaskIsolated(session.targetTaskId))
      )
        return;
    } else if (
      !taskId ||
      !currentTask ||
      isTaskIsolated(taskId) ||
      activeTaskIdRef.current !== taskId ||
      (session && session.targetTaskId !== taskId)
    )
      return;
    const pendingIds = localSubmissionsRef.current
      .filter(pendingHere)
      .map((entry) => entry.operationId);
    // While the end of a goal's turn is judged, the goal is all there is.
    const goalOnly = !taskHasWork(currentTask) && pendingIds.length === 0;
    if (goalOnly && currentTask?.goal?.state !== "active") return;
    if (taskId && cancelPendingTasks.current.has(taskId)) return;
    if (taskId) setCancelPendingForTask(taskId, true);
    const token = controller.begin(scope, currentTask, pendingIds);
    const current = () => bridgeGenerationRef.current === generation;
    const target = (id: string) => {
      if (current()) controller.target(token, id);
    };
    try {
      let localOnly = false;
      try {
        if (session) ({ localOnly } = await session.stop(target));
        else if (taskId) {
          await stopTask(taskId);
        }
      } catch (error) {
        if (!current()) return;
        controller.settle(
          token,
          error instanceof BridgeCommandTimeoutError ? "unknown" : "failed",
          diagnosticSecurityEpoch === snapshotStore.get()?.securityEpoch
            ? errorText(error)
            : undefined,
        );
        await refreshSnapshot().catch(() => undefined);
        return;
      }
      if (!current()) return;
      if (token.taskId && !localOnly && !goalOnly)
        controller.settle(token, "awaiting");
      else controller.retire(token);
      await refreshSnapshot().catch(() => undefined);
    } finally {
      if (current() && taskId) setCancelPendingForTask(taskId, false);
    }
  }

  // The view scope asks the Host for these messages' receipts.
  const receipts = useMemo(
    () =>
      localSubmissions.flatMap((entry) =>
        entry.taskId && pendingSubmission(entry)
          ? [{ taskId: entry.taskId, operationId: entry.operationId }]
          : [],
      ),
    [localSubmissions],
  );
  const visibleSubmissions = localSubmissions.filter(
    (entry) =>
      (newTaskDraftActive
        ? entry.scope === composerDraftScope
        : entry.taskId === activeTaskId) &&
      !taskHasSubmission(activeTask ?? undefined, entry.operationId),
  );
  const currentStopFeedback = stopFeedback.find((entry) =>
    newTaskDraftActive
      ? entry.scope === composerDraftScope
      : entry.taskId === activeTask?.id,
  );
  const stopRequestPending = stopFeedbackController.current.pending(
    composerDraftScope,
    newTaskDraftActive ? null : activeTask,
  );
  return {
    localSubmissionCount,
    currentSubmissionPending,
    taskOperationInFlight: taskHasWork(activeTask),
    taskIdentityPending,
    /** The records, for the attachments a rejected one still holds. */
    records: {
      current: () => localSubmissionsRef.current,
      // Ready grants from rejected sends yield when the user adds files.
      stripAttachments: (ids: ReadonlySet<string>) =>
        setLocalSubmissions((entries) =>
          entries.map((entry) =>
            ids.has(entry.operationId) && entry.draft.kind === "multimodal"
              ? {
                  ...entry,
                  draft: draftWithoutAttachments(entry.draft, true),
                }
              : entry,
          ),
        ),
    },
    receipts,
    /**
     * The shown draft's or Task's messages the Host does not show yet that
     * read in the conversation; `queued` are those that read in the queue.
     */
    ...placeLocalSubmissions(
      newTaskDraftActive ? null : activeTask,
      visibleSubmissions,
    ),
    /** Whether `entry` may be sent again from its own record now. */
    canResend: (entry: LocalTaskSubmission) =>
      localResendAvailable(entry, bridgeGenerationRef.current),
    resend: resendLocalSubmission,
    remove: deleteLocalSubmission,
    send,
    cancelRun,
    /** The stop's feedback for the shown draft or Task, if any. */
    stopFeedback: currentStopFeedback,
    stopRequestPending,
    /** Whether the shown Task's current Run is being asked to stop. */
    requestingStop: Boolean(
      stopRequestPending &&
      currentStopFeedback?.runId === activeTask?.currentRunId,
    ),
    stopDisabled:
      bridgeUnavailable ||
      stopRequestPending ||
      Boolean(activeTask && activeTask.id in cancelPending) ||
      Boolean(
        activeTask?.currentRunPhase === "stopping" &&
        !activeTask.inputSubmissions.some(
          (record) => record.state === "waiting",
        ) &&
        !currentSubmissionPending,
      ),
    startGeneration,
    securityInvalidated,
    acceptSnapshot,
    retainedTaskIds,
    snapshotListed,
    takeDraftFor,
    keepDraftFor,
    forgetDraftSource,
    retainTask,
  };
}

export type ComposerSubmission = ReturnType<typeof useComposerSubmission>;
