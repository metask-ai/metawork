import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type {
  AppSnapshot,
  ApprovalMode,
  InputDelivery,
  MessageIdentity,
  ModelRef,
  RunInputSkillView,
  RunInputView,
  SendInputReason,
  SentInputView,
  SkillCatalogView,
  SkillManagementView,
  TaskCreateReason,
  TaskModelSelectionReason,
  TaskSummary,
  TaskView,
  WorkspaceChoice,
  FileTarget,
  WorkspaceView,
} from "../../../contracts/contracts.ts";
import {
  goalWords,
  sentTextDraft,
  withGoalWords,
} from "../../../contracts/goal-command.ts";
import type { BridgeClient } from "../../../services/client.ts";
import {
  useHostCommand,
  useHostCommandPending,
  type HostCommandCall,
} from "../../../services/react/host-command.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";
import { useI18n, type MessageId } from "../../../i18n/context.ts";
import {
  attentionStatus,
  type FeedbackToken,
  type ShellStatus,
  type StatusAudience,
} from "../../../stores/feedback-state.ts";
import { metaskAdmission } from "../../../stores/model-setup.ts";
import { navigationStore } from "../../../stores/navigation.ts";
import {
  modelDisplayLabel,
  newTaskModelSelectionState,
} from "../../../stores/new-task-model-selection.ts";
import { handoffDraftKey } from "../../../stores/handoff-drafts.ts";
import { useStore } from "../../../stores/react/use-store.ts";
import { orderedProjects } from "../../../stores/selectors.ts";
import { snapshotStore } from "../../../stores/snapshot.ts";
import {
  workspaceConversationFile,
  type ConversationFile,
} from "../conversation-files.ts";
import { newComposerOperationId, unscopedNewTaskDraftId } from "../drafts.ts";
import { createTaskInputHistoryReader } from "../input-history.ts";
import { queuedMessageEdit, type QueuedMessage } from "../message-queue.ts";
import type { GoalAction } from "../GoalLine.tsx";
import type { QueueAction } from "../MessageQueue.tsx";
import { draftWithReturned, returnedMessages } from "../returned-messages.ts";
import {
  composerDraftHasContent,
  composerDraftText,
  composerDraftToRunInput,
  composerDraftWithinLimits,
  draftSkillSelection,
  draftWithSkillCandidate,
  isSkillDraftCurrent,
  maxSkillArguments,
  reconcileSkillDraft,
  resolveSlashCandidates,
  resolveSlashCommandStates,
  type ComposerDraft,
  type ComposerSkillSelection,
  type SlashCommandName,
  type SlashCommandState,
} from "../slash.ts";
import {
  maxLocalTaskSubmissions,
  taskHasSubmission,
} from "../submitTaskInstruction.ts";
import { taskModelSelectionState } from "../task-model-selection.ts";
import { automaticWorkspaceOptionId } from "../WorkspaceContextSelector.tsx";
import { useComposerAttachments, type DraftAudience } from "./attachments.ts";
import type { ComposerDrafts } from "./drafts.ts";
import { handoffInput, useComposerHandoff } from "./handoff.ts";
import { useComposerQuotes } from "./quotes.ts";
import {
  useComposerSubmission,
  type ComposerNavigation,
  type LocalSubmissionAnchor,
} from "./submission.ts";

/** What starting a new task with a Skill came to (skills' `SkillUseResult`). */
export type SkillStartResult =
  "opened" | "skill_unavailable" | "draft_too_large" | "connection_unavailable";

/**
 * The Host requests the Composer sends itself: the shown Task's model
 * choice, the refresh of its Skill catalog, the reads of the Task's earlier
 * messages for the input history, and the check of a referenced file before
 * it is sent. The submission and the handoff send their own.
 */
type ComposerHost = {
  tasks: Pick<
    BridgeClient["tasks"],
    | "selectModel"
    | "insertInput"
    | "interruptWithInput"
    | "withdrawInput"
    | "stopInput"
    | "controlGoal"
    | "deleteInput"
    | "sendInput"
  >;
  workspaces: Pick<BridgeClient["workspaces"], "refreshSkillCatalog">;
  skills: Pick<BridgeClient["skills"], "refreshCatalog">;
  files: Pick<BridgeClient["files"], "action">;
} & Pick<BridgeClient, "fetchSnapshot">;

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

type MutationReason =
  TaskCreateReason | SendInputReason | TaskModelSelectionReason;
function mutationReasonMessageId(reason: MutationReason): MessageId {
  return `mutation.reason.${reason}`;
}

/** What each of the queue's actions is called where its answer is lost. */
const queueOperations = {
  insert: "operation.input_insert",
  interrupt: "operation.input_interrupt",
  edit: "operation.input_withdraw",
  remove: "operation.input_delete",
} as const satisfies Record<QueueAction, MessageId>;

/** What a file menu's reference into the draft came to. */
type FileReferenceResult =
  "edit_prepared" | "cancelled" | "edit_reported" | "edit_unavailable";

/**
 * The operation feedback, as the Composer writes it. The
 * feedback store's writer, which only the app layer holds (R8), is handed in.
 */
export type ComposerFeedback = {
  begin(source: string, audience: StatusAudience): FeedbackToken;
  settle(
    token: FeedbackToken,
    status: ShellStatus | null,
    diagnosticSecurityEpoch?: string,
  ): void;
  observeLocal(source: string, status: ShellStatus | null): void;
};

export type ComposerInput = {
  /** The snapshot the App renders. */
  snapshot: AppSnapshot;
  activeTask: TaskView | null;
  activeTaskId: string | null;
  selectedTaskSummary: TaskSummary | undefined;
  newTaskDraftActive: boolean;
  drafts: ComposerDrafts;
  /** The Composer's Skill catalog, read for the draft's directory (skills). */
  skillCatalog: SkillCatalogView;
  /** A Task operation holds the shown Task, or the session is unavailable. */
  taskMutationDisabled: boolean;
  /** The connection's generation now, for the continuations after an await. */
  generationNow: { readonly current: string };
  feedback: ComposerFeedback;
  /** The directory chooser of the workspaces feature. */
  workspaceChoices: {
    choose(
      feedback: NonNullable<HostCommandCall<WorkspaceChoice>["feedback"]>,
    ): Promise<WorkspaceChoice | null>;
  };
  /** Whether a conversation file can go into the draft (app layer). */
  conversationFileReferable(
    file: ConversationFile,
    draft: {
      allowed: boolean;
      task: TaskView | null | undefined;
      workspaces: readonly WorkspaceView[];
      current: boolean;
      scope: string;
    },
  ): boolean;
  /** The files kept of a sent message (app layer). */
  messageFiles(
    taskId: string,
    message: MessageIdentity,
    input: RunInputView,
  ): ConversationFile[];
  /** The slash commands that act elsewhere: a new task, the compaction. */
  slash: { newTask(): void; compact(): void };
  /** Opens the unscoped new task's draft (App's navigation). */
  openNewTaskDraft(): void;
  /** Where the submission and the handoff take the person (navigation). */
  navigation: ComposerNavigation;
  /** The Run's: where a message sent now reads in `task` (features/tasks). */
  readingAnchor(task: TaskView | null, sequence: number): LocalSubmissionAnchor;
  /** The Run's: keeps a Task's history back to `runId` (features/tasks). */
  retainHistory(taskId: string, runId: string): void;
  /** The Run's: notes a message the user sends to a Task (features/tasks). */
  noteSentInput(
    taskId: string,
    operationId: string,
    delivery: InputDelivery | "in_place",
  ): void;
};

/** Under which it is told that a model not taken left the messages unsent. */
const returnedForModelKey = (taskId: string) => `task-model-returned:${taskId}`;

/**
 * The Composer: what the next message is, which model and
 * approval mode it goes with, the files it holds, whether it can be sent,
 * and the commands it runs itself — the shown Task's model choice, its
 * directory, its Skill catalog refresh, the input history and a Run's input
 * put back into it — with its submission and stop (hooks/submission.ts)
 * and the inbox handoff in the new task's draft (hooks/handoff.ts). The App
 * holds the one instance.
 */
export function useComposer(input: ComposerInput) {
  const {
    snapshot,
    activeTask,
    activeTaskId,
    selectedTaskSummary,
    newTaskDraftActive,
    skillCatalog,
    taskMutationDisabled,
  } = input;
  const {
    taskDrafts,
    newTaskDrafts,
    newTaskDraftId,
    composerDraft,
    updateComposerDraft,
    composerDraftRef,
    composerDraftScope,
    composerDraftScopeRef,
    composerWorkspaceId,
    composerWorkspace,
    newTaskWorkspaceReady,
    personalComposerCatalog,
    submissionSessions: {
      sessions: submissionSessions,
      release: releaseNewTaskSubmission,
      instance: submissionInstance,
    },
  } = input.drafts;
  const { handoff, handoffId, handoffLocked, setHandoffId, setHandoffNotice } =
    input.drafts.handoffDraft;
  const workspaceChoices = input.workspaceChoices;
  const { t } = useI18n();
  const client: ComposerHost = useHostClient();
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
  const {
    begin: beginOperationFeedback,
    settle: settleOperationFeedback,
    observeLocal: observeLocalFeedback,
  } = input.feedback;
  const appMutationDisabled = bridgeUnavailable;
  const workspaceChoosing = useHostCommandPending("workspace.choose");
  const projects = useMemo(
    () => orderedProjects(snapshot.workspaces),
    [snapshot.workspaces],
  );
  // The shown Task's model choice holds `task:<id>`, one at
  // a time whichever feature starts the Task's operations.
  const taskOperation = useHostCommand({ exclusive: true });
  const [newTaskApprovalOverride, setNewTaskApprovalOverride] =
    useState<ApprovalMode | null>(null);
  const [newTaskRequestedModel, setNewTaskRequestedModel] =
    useState<ModelRef | null>(null);
  const composerCatalogRefreshPending = useRef(new Set<string>());
  const composer = useRef<HTMLTextAreaElement>(null);
  const composerModelTrigger = useRef<HTMLButtonElement>(null);
  const newTaskApprovalMode =
    newTaskApprovalOverride ?? snapshot.permissions.defaultMode;
  const [inputHistoryReader] = useState(createTaskInputHistoryReader);
  const attachmentAudience = useRef<DraftAudience>({
    scope: composerDraftScope,
    generation: bridgeGeneration,
    route,
    settingsOpen,
    searchOpen,
  });
  const audience = attachmentAudience.current;
  if (
    audience.scope !== composerDraftScope ||
    audience.generation !== bridgeGeneration ||
    audience.route !== route ||
    audience.settingsOpen !== settingsOpen ||
    audience.searchOpen !== searchOpen
  )
    attachmentAudience.current = {
      scope: composerDraftScope,
      generation: bridgeGeneration,
      route,
      settingsOpen,
      searchOpen,
    };
  // The submission and the stop (hooks/submission.ts).
  const submission = useComposerSubmission({
    snapshot,
    activeTask,
    activeTaskId,
    newTaskDraftActive,
    drafts: input.drafts,
    generationNow: input.generationNow,
    textarea: composer,
    audience: attachmentAudience,
    clearNewTaskChoices: () => {
      setNewTaskApprovalOverride(null);
      setNewTaskRequestedModel(null);
    },
    navigation: input.navigation,
    readingAnchor: input.readingAnchor,
    retainHistory: input.retainHistory,
    noteSentInput: input.noteSentInput,
  });
  const { localSubmissionCount, taskIdentityPending, taskOperationInFlight } =
    submission;
  // The inbox handoff in the new task's draft (hooks/handoff.ts).
  const handoffState = useComposerHandoff({
    snapshot,
    newTaskDraftActive,
    drafts: input.drafts,
    generationNow: input.generationNow,
    audience: attachmentAudience,
    submission,
    setNewTaskApprovalOverride,
    setNewTaskRequestedModel,
    navigation: input.navigation,
  });
  const taskCanCompose =
    newTaskDraftActive || Boolean(activeTask?.inputAcceptance.available);
  const taskDraftAction = {
    task: activeTask,
    allowed: taskCanCompose && !newTaskDraftActive && !bridgeUnavailable,
    prepareRunInput: !taskOperationInFlight,
    audience: attachmentAudience.current,
    workspaces: snapshot.workspaces,
  };
  const taskDraftActionContext = useRef(taskDraftAction);
  taskDraftActionContext.current = taskDraftAction;
  // The files the draft holds (hooks/attachments.ts).
  const {
    attachmentView,
    attachmentRemoving,
    attachmentRemoval,
    attachmentBusy,
    referenceCheck,
    checkingReferences,
    setCheckingReferences,
    attachmentError,
    setAttachmentError,
    attachmentErrorReports,
    attachmentBusyRef,
    attachmentOperation,
    loadAttachmentThumbnail,
    loadAttachmentPreview,
    releaseRejectedDraftAttachments,
    addAttachments,
    removeAttachment,
    pruneDrafts,
    attachmentInputMode,
  } = useComposerAttachments({
    snapshot,
    activeTask,
    newTaskDraftActive,
    drafts: input.drafts,
    audience: attachmentAudience,
    generationNow: input.generationNow,
    taskCanCompose,
    taskMutationDisabled,
    submissions: submission.records,
  });
  const handoffBlocksSubmission =
    newTaskDraftActive &&
    handoffId !== null &&
    !taskIdentityPending &&
    (!handoff || !composerWorkspace || handoffLocked);
  const currentComposerDraft = reconcileSkillDraft(composerDraft, skillCatalog);
  useEffect(() => {
    inputHistoryReader.clear();
  }, [
    inputHistoryReader,
    bridgeGeneration,
    snapshot.securityEpoch,
    snapshot.historyEpoch,
    activeTaskId,
    newTaskDraftActive,
  ]);
  useEffect(() => () => inputHistoryReader.clear(), [inputHistoryReader]);
  useEffect(() => {
    if (currentComposerDraft !== composerDraft) {
      composerDraftRef.current = currentComposerDraft;
      updateComposerDraft(currentComposerDraft);
    }
  }, [composerDraft, currentComposerDraft, updateComposerDraft]);
  const skillDraftCurrent =
    draftSkillSelection(composerDraft) === null ||
    isSkillDraftCurrent(composerDraft, skillCatalog);
  const outgoingDraft = handoffInput(
    currentComposerDraft,
    handoff
      ? newTaskDrafts.originalMessage(handoffDraftKey(handoff.operationId))
      : undefined,
  );
  const composerRunInput =
    outgoingDraft && composerDraftToRunInput(outgoingDraft);
  const newTaskModelState = newTaskModelSelectionState(
    snapshot.models,
    handoff?.model ?? newTaskRequestedModel,
  );
  const composerContentReady =
    outgoingDraft !== null &&
    composerDraftHasContent(outgoingDraft) &&
    composerRunInput !== null &&
    composerDraftWithinLimits(composerDraft) &&
    skillDraftCurrent;
  const canCreateTask =
    snapshot.newTaskAdmission.available &&
    newTaskWorkspaceReady &&
    newTaskModelState.valid &&
    !metaskAdmission(
      snapshot.newTaskAdmission,
      newTaskModelState.intent?.targetModelRef,
    );
  const canSubmit =
    taskCanCompose &&
    // Another application has the conversation, or its news is not here yet:
    // writing goes on, only sending waits.
    (newTaskDraftActive || activeTask?.sharing?.controls.send !== false) &&
    !handoffBlocksSubmission &&
    !checkingReferences &&
    composerContentReady &&
    !attachmentBusy &&
    !bridgeUnavailable &&
    !workspaceChoosing &&
    localSubmissionCount < maxLocalTaskSubmissions &&
    (!newTaskDraftActive || taskIdentityPending || canCreateTask);
  const inputDisabledReason: MessageId | undefined =
    localSubmissionCount >= maxLocalTaskSubmissions
      ? "input.local_capacity"
      : undefined;
  const taskIntent = activeTask?.modelIntent;
  const taskModelState = taskModelSelectionState(
    activeTask,
    newTaskModelState.options,
  );
  const { options: modelOptions, selectedModelId } = newTaskDraftActive
    ? newTaskModelState
    : taskModelState;
  const composerModelOption = modelOptions.find(
    (option) => option.selectionId === selectedModelId,
  );
  const composerModelMetadata = composerModelOption?.metadata;
  const imageDeclaredUnsupported =
    composerDraft.kind === "multimodal" &&
    composerModelMetadata?.capabilities.imageInput === false &&
    composerDraft.attachments.some((attachment) => attachment.kind === "image");
  const attachmentModelWarning = imageDeclaredUnsupported
    ? ("image" as const)
    : null;
  const selectedModelLabel =
    newTaskModelState.selectedModelLabel || t("account.choose_model");
  const taskModelLabel = taskIntent
    ? modelDisplayLabel(snapshot.models, taskIntent.modelRef)
    : activeTask
      ? activeTask.binding.model
      : selectedModelLabel;
  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  async function refreshCommittedView() {
    await refreshSnapshot().catch(() => undefined);
  }
  async function selectModelForTask(selectionId: string) {
    const task = activeTask;
    const option = taskModelState.options.find(
      (option) => option.selectionId === selectionId,
    );
    if (!task || !option || bridgeUnavailable) return;
    // Held under the Task's key. The choice reads the view and settles its
    // feedback itself, for an answer of an older generation too.
    await taskOperation.run(() => sendTaskModelChoice(task, option), {
      key: `task:${task.id}`,
    });
  }
  /** Another model or effort is chosen: what the last one left behind is over. */
  function forgetReturnedForModel() {
    if (activeTask)
      observeLocalFeedback(returnedForModelKey(activeTask.id), null);
  }
  async function sendTaskModelChoice(
    task: NonNullable<typeof activeTask>,
    option: (typeof taskModelState.options)[number],
  ) {
    const feedbackToken = beginOperationFeedback(`task-model:${task.id}`, {
      scope: "task",
      taskId: task.id,
    });
    forgetReturnedForModel();
    try {
      const result = await client.tasks.selectModel(
        task.id,
        task.modelIntent?.selectionRevision ?? "0",
        option.modelRef,
        option.sourceGeneration,
        option.catalogGeneration,
      );
      if (!result.accepted) {
        await refreshSnapshot().catch(() => undefined);
        settleOperationFeedback(
          feedbackToken,
          attentionStatus(mutationReasonMessageId(result.reason), {
            scope: "task",
            taskId: task.id,
          }),
        );
        return;
      }
      settleOperationFeedback(feedbackToken, null);
      await refreshCommittedView();
    } catch (error) {
      await refreshSnapshot().catch(() => undefined);
      settleOperationFeedback(
        feedbackToken,
        attentionStatus(
          "feedback.unconfirmed",
          {
            scope: "task",
            taskId: task.id,
          },
          {
            diagnostic: errorText(error),
            values: { operation: t("operation.execution") },
          },
        ),
        snapshot.securityEpoch,
      );
    }
  }
  function beginDraftContextChange() {
    const session = submissionSessions.current.get(
      `${bridgeGenerationRef.current}:${composerDraftScopeRef.current}`,
    );
    return (
      !appMutationDisabled &&
      !handoffLocked &&
      !(session && !session.creationUnknown) &&
      !workspaceChoosing
    );
  }
  function reportDraftPreserved(targetId: string) {
    const targetScope = `new-task:${targetId}:${submissionInstance(targetId)}`;
    const audience = { scope: "workspace" as const, workspaceId: null };
    const token = beginOperationFeedback(
      `workspace:selection:${targetScope}`,
      audience,
    );
    settleOperationFeedback(
      token,
      attentionStatus("task.draft_preserved", audience),
    );
  }
  function retireUnknownDraftSubmission() {
    const key = `${bridgeGenerationRef.current}:${composerDraftScope}`;
    const session = submissionSessions.current.get(key);
    if (session?.creationUnknown && newTaskDraftId) {
      releaseNewTaskSubmission(key);
    }
  }
  async function chooseWorkspaceForDraft() {
    if (!beginDraftContextChange()) return null;
    const requestedAudience = attachmentAudience.current;
    const current = () => attachmentAudience.current === requestedAudience;
    const result = await workspaceChoices.choose({
      source: `workspace:selection:${composerDraftScope}`,
      audience: {
        scope: "workspace",
        workspaceId: composerWorkspaceId ?? null,
      },
      // A failure shows only while the draft that asked is still in view.
      settle: (outcome) => {
        if (outcome.kind === "settled" || !current()) return null;
        const diagnostic = errorText(outcome.error);
        return attentionStatus(
          diagnostic === "WorkspaceDirectoryCapacity"
            ? "workspace.directory_capacity"
            : "workspace.selection_failed",
          { scope: "workspace", workspaceId: null },
          { diagnostic },
        );
      },
    });
    if (!result?.selected || !current()) return null;
    retireUnknownDraftSubmission();
    newTaskDrafts.setDirectory({
      kind: "explicit",
      workspaceId: result.workspaceId,
    });
    return result;
  }
  function setDraftWorkspaceById(workspaceId: string) {
    if (!beginDraftContextChange()) return;
    if (
      workspaceId !== automaticWorkspaceOptionId &&
      !projects.some(
        (workspace) =>
          workspace.id === workspaceId &&
          workspace.authorization === "available",
      )
    )
      return;
    retireUnknownDraftSubmission();
    newTaskDrafts.setDirectory({
      kind: "explicit",
      workspaceId:
        workspaceId === automaticWorkspaceOptionId ? null : workspaceId,
    });
    window.requestAnimationFrame(() => composer.current?.focus());
  }

  // The queue's own actions (features/composer/message-queue.ts). Each names
  // the message only; the Task decides, and the snapshot shows the result.
  const queueActions = useRef(new Set<string>());
  async function queueAction(
    /** The Task as the user sees it: an `interrupt` names its Run. */
    { id: taskId, currentRunId }: TaskView,
    message: QueuedMessage,
    action: QueueAction,
  ) {
    const operationId = message.submission.operationId;
    const key = `queue:${taskId}:${operationId}`;
    if (bridgeUnavailable || queueActions.current.has(key)) return;
    queueActions.current.add(key);
    const audience: StatusAudience = { scope: "task", taskId };
    const draftReady = taskDrafts.ready;
    const feedbackToken = beginOperationFeedback(key, audience);
    try {
      if (action === "insert") {
        input.noteSentInput(taskId, operationId, "current_run");
        const result = await client.tasks.insertInput(taskId, operationId);
        settleOperationFeedback(
          feedbackToken,
          result.accepted || result.reason === "task_unavailable"
            ? null
            : attentionStatus(
                `queue.insert_blocker.${result.reason}`,
                audience,
              ),
        );
        return;
      }
      if (action === "interrupt") {
        const result = await client.tasks.interruptWithInput(
          taskId,
          currentRunId,
          operationId,
        );
        if (result.accepted)
          input.noteSentInput(taskId, operationId, "in_place");
        settleOperationFeedback(
          feedbackToken,
          result.accepted || result.reason === "task_unavailable"
            ? null
            : attentionStatus(
                result.reason === "run_changed" ||
                  result.reason === "history_unconfirmed"
                  ? `queue.interrupt_${result.reason}`
                  : `queue.insert_blocker.${result.reason}`,
                audience,
              ),
        );
        return;
      }
      if (action === "remove") {
        const result = await client.tasks.withdrawInput(taskId, operationId);
        settleOperationFeedback(
          feedbackToken,
          result.withdrawn
            ? null
            : attentionStatus(`queue.withdraw.${result.reason}`, audience),
        );
        return;
      }
      if (await stopWaiting(taskId, operationId, feedbackToken))
        await editStopped(taskId, message, draftReady);
    } catch {
      settleOperationFeedback(
        feedbackToken,
        attentionStatus("feedback.unconfirmed", audience, {
          values: { operation: t(queueOperations[action]) },
        }),
      );
    } finally {
      // The message offers its buttons until the view shows what came of it.
      await refreshSnapshot().catch(() => undefined);
      queueActions.current.delete(key);
    }
  }
  /**
   * Stops a waiting message on the Host (#701): it stays in the record, with
   * its one resend, until its text is elsewhere. Whether it is stopped,
   * whoever stopped it; what did not stop says why.
   */
  async function stopWaiting(
    taskId: string,
    operationId: string,
    feedbackToken: FeedbackToken,
  ) {
    const result = await client.tasks
      .stopInput(taskId, operationId)
      .catch(() => null);
    let stopped = result?.stopped === true;
    if (!stopped) {
      // It was stopped before, or the answer was lost: the record says, by
      // this message's operation id. Its absence proves nothing.
      await refreshSnapshot().catch(() => undefined);
      stopped =
        snapshotStore
          .get()
          ?.tasks.find((candidate) => candidate.id === taskId)
          ?.inputSubmissions.some(
            (record) =>
              record.submission.operationId === operationId &&
              record.state === "cancelled",
          ) === true;
    }
    settleOperationFeedback(
      feedbackToken,
      stopped
        ? null
        : attentionStatus(
            result && !result.stopped
              ? `queue.withdraw.${result.reason}`
              : "feedback.unconfirmed",
            { scope: "task", taskId },
            { values: { operation: t(queueOperations.edit) } },
          ),
    );
    return stopped;
  }
  /**
   * A message an edit stopped goes into the composer if that is still
   * empty, and its stopped copy leaves the conversation once the Host has
   * recorded the draft: until then the copy is the message's only durable
   * form, so a draft the Host did not record keeps it. A composer that
   * filled while the Host answered leaves the message in the conversation
   * as stopped, and says so once: nothing is merged, sent or dropped
   * (#701). So does a draft that was not read yet. Its files come back to be
   * chosen again, as on every edit.
   */
  async function editStopped(
    taskId: string,
    message: QueuedMessage,
    draftReady: boolean,
  ) {
    const operationId = message.submission.operationId;
    const key = `queue-edit:${taskId}:${operationId}`;
    const audience: StatusAudience = { scope: "task", taskId };
    if (!draftReady) {
      observeLocalFeedback(
        key,
        attentionStatus("turn_start.return_kept", audience),
      );
      return;
    }
    const edited = queuedMessageEdit(
      message,
      taskDrafts.getDraft(taskId),
      (queued) => composerDraftFromRunInput(queued.input),
    );
    if (!("draft" in edited)) {
      observeLocalFeedback(
        key,
        attentionStatus(
          edited.blocked === "queue.edit_blocked.draft"
            ? "queue.edit_kept_stopped"
            : edited.blocked,
          audience,
        ),
      );
      return;
    }
    const recorded = taskDrafts.persistDraft(taskId, edited.draft);
    composer.current?.focus({ preventScroll: true });
    if (!(await recorded.catch(() => false))) {
      observeLocalFeedback(
        key,
        attentionStatus("queue.edit_copy_kept", audience),
      );
      return;
    }
    // A copy the Host still keeps after a lost delete stays a stopped
    // message the user can delete; nothing is lost either way.
    await client.tasks.deleteInput(taskId, operationId).catch(() => undefined);
  }

  /** By Task, what this window put at the beginning of its draft. */
  const returnedFront = useRef(new Map<string, string>());
  /**
   * The user cancels a message before its Run: its text goes back into the
   * input, before what was typed since, or it stays in the conversation as
   * stopped.
   */
  async function returnTurnStart(operationId: string) {
    const taskId = activeTask?.id;
    const record = activeTask?.inputSubmissions.find(
      (candidate) => candidate.submission.operationId === operationId,
    );
    const key = `queue:${taskId}:${operationId}`;
    if (!taskId || bridgeUnavailable || queueActions.current.has(key)) return;
    // A round toward the goal is no message: it has no text to give back.
    if (!record) {
      if (activeTask.goal)
        await client.tasks.stopInput(taskId, operationId).catch(() => {});
      return;
    }
    queueActions.current.add(key);
    const audience: StatusAudience = { scope: "task", taskId };
    const draftReady = taskDrafts.ready;
    try {
      const feedbackToken = beginOperationFeedback(key, audience);
      if (!(await stopWaiting(taskId, operationId, feedbackToken))) return;
      // A message that stood in no queue is an edit: it goes back to its
      // editor (features/tasks). A retry is offered again by its turn.
      if (record.queue === null || record.input.kind === "retry") return;
      const next = draftReady
        ? draftWithReturned(
            [record],
            taskDrafts.getDraft(taskId),
            returnedFront.current.get(taskId),
          )
        : null;
      if (next) returnedFront.current.set(taskId, next.front);
      const saved =
        next !== null &&
        (await taskDrafts.persistDraft(taskId, next.draft).catch(() => false));
      if (!saved) {
        observeLocalFeedback(
          `turn-start:${taskId}:${operationId}`,
          attentionStatus("turn_start.return_kept", audience),
        );
        return;
      }
      await client.tasks
        .deleteInput(taskId, operationId)
        .catch(() => undefined);
      composer.current?.focus({ preventScroll: true });
    } finally {
      // The message offers its buttons until the view shows what came of it.
      await refreshSnapshot().catch(() => undefined);
      queueActions.current.delete(key);
    }
  }

  /**
   * Messages the Host gave back, because another application had written
   * meanwhile, the model chosen for them was not taken, or the model has no
   * room for them, go back into the input, before what was typed since. As with a
   * stopped message, the copy in the conversation goes only once the Host has
   * recorded the draft: a failure in between leaves the text twice, never not
   * at all.
   */
  const returnedToDraft = useRef(new Set<string>());
  const returnFileRef = useRef<
    (file: ConversationFile) => Promise<FileReferenceResult>
  >(async () => "edit_unavailable");
  const turnStart =
    snapshot.taskPage && snapshot.taskPage.task.id === activeTask?.id
      ? snapshot.taskPage.turnStart
      : null;
  const returned = newTaskDraftActive
    ? []
    : returnedMessages(activeTask, turnStart);
  const returnedKey = returned
    .map((record) => record.submission.operationId)
    .join(",");
  // A Skill's draft holds arguments, and takes no text before them: what comes
  // back waits until it has gone.
  const returnedReady =
    returnedKey !== "" &&
    taskDrafts.ready &&
    !bridgeUnavailable &&
    composerDraft.kind !== "skill";
  useEffect(() => {
    const taskId = activeTask?.id;
    if (!returnedReady || !taskId) return;
    const held = returnedToDraft.current;
    const mark = (operationId: string) => `${taskId}:${operationId}`;
    const waiting = returned.filter(
      (record) => !held.has(mark(record.submission.operationId)),
    );
    const next = draftWithReturned(
      waiting,
      taskDrafts.getDraft(taskId),
      returnedFront.current.get(taskId),
    );
    if (!next) return;
    returnedFront.current.set(taskId, next.front);
    for (const operationId of next.operationIds) held.add(mark(operationId));
    void (async () => {
      const recorded = await taskDrafts
        .persistDraft(taskId, next.draft)
        .catch(() => false);
      if (!recorded) return;
      // A refused message's files go in after its text, each a copy the Host
      // makes of the one it kept. Until then, and for one that cannot be had
      // any more, the draft says that they are to be chosen again.
      for (const { refusedInput, input: sent, submission } of waiting)
        if (refusedInput && next.operationIds.includes(submission.operationId))
          for (const file of input.messageFiles(
            taskId,
            { kind: "submission", operationId: submission.operationId },
            sent,
          ))
            await returnFileRef.current(file);
      const missingReferenceId =
        turnStart?.state === "returned" ? turnStart.operationId : null;
      for (const operationId of next.operationIds)
        await client.tasks
          .deleteInput(
            taskId,
            operationId,
            operationId === missingReferenceId
              ? { returnedToDraft: true }
              : undefined,
          )
          .catch(() => undefined);
      // Why the model stays is told by the choice itself. That nothing was
      // sent with it is told here, beside that and never in place of it. Sent
      // again an edit is a message like any other, and that is told too.
      const reasons = waiting
        .filter(({ submission }) =>
          next.operationIds.includes(submission.operationId),
        )
        .map(({ reason }) => reason);
      const edited = reasons.includes("edit_model_not_changed");
      if (edited || reasons.includes("model_not_changed")) {
        const audience: StatusAudience = { scope: "task", taskId };
        observeLocalFeedback(
          returnedForModelKey(taskId),
          attentionStatus(
            edited
              ? "task.model.edit_returned"
              : "task.model.messages_returned",
            audience,
          ),
        );
      }
      await refreshSnapshot().catch(() => undefined);
    })();
    // The key names the messages; the rest of them follows the key.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [client, activeTask?.id, returnedKey, returnedReady]);

  function composerDraftFromRunInput(
    input: SentInputView,
  ): ComposerDraft | null {
    if (input.kind === "retry" || input.redacted) return null;
    const quotes = input.quotes ?? [];
    if (input.kind === "text")
      return { kind: "text", text: sentTextDraft(input.text), quotes };
    // The attachments were consumed by the Run: their files are chosen again,
    // and a selected Skill comes back as a Skill draft holding the text.
    if (input.kind === "multimodal")
      return input.skill
        ? {
            kind: "skill",
            ...skillSelectionFromRunInput(input.skill),
            argumentValues: input.text ? [input.text] : [],
            quotes,
            attachmentsReloadRequired: true,
          }
        : {
            kind: "text",
            text: sentTextDraft(input.text ?? ""),
            quotes,
            attachmentsReloadRequired: true,
          };
    return {
      kind: "skill",
      ...skillSelectionFromRunInput(input),
      argumentValues: input.argumentValues,
      quotes,
    };
  }
  function skillSelectionFromRunInput(
    input: RunInputSkillView,
  ): ComposerSkillSelection {
    const descriptor = skillCatalog.skills.find(
      (skill) => skill.skillId === input.skillId,
    );
    const confirmed =
      descriptor && skillCatalog.revision === input.catalogRevision;
    return {
      skillId: input.skillId,
      ...(confirmed ? { skillPolicyKey: descriptor.skillPolicyKey } : {}),
      invocationName: input.invocationName,
      displayName: input.displayName,
      catalogRevision: input.catalogRevision,
      selectionRevision: skillCatalog.selectionRevision ?? "0",
      argumentNames: confirmed ? descriptor.argumentNames : [],
      maxValues: confirmed
        ? Math.min(descriptor.maxValues, maxSkillArguments)
        : maxSkillArguments,
    };
  }
  async function refreshComposerSkillCatalog() {
    if (bridgeUnavailable) return;
    const workspace = personalComposerCatalog ? null : composerWorkspace;
    if (!personalComposerCatalog && !workspace) return;
    const key = `${bridgeGenerationRef.current}:${workspace ? `${workspace.id}:${workspace.epoch}` : "personal"}`;
    if (composerCatalogRefreshPending.current.has(key)) return;
    composerCatalogRefreshPending.current.add(key);
    const audience: StatusAudience = {
      scope: "workspace",
      workspaceId: workspace?.id ?? null,
    };
    const feedbackToken = beginOperationFeedback(
      `composer-catalog:${composerDraftScope}`,
      audience,
    );
    try {
      const result = workspace
        ? await client.workspaces.refreshSkillCatalog(
            workspace.id,
            workspace.epoch,
          )
        : await client.skills.refreshCatalog();
      if (!result.accepted && result.reason !== "catalog_loading") {
        settleOperationFeedback(
          feedbackToken,
          attentionStatus(mutationReasonMessageId(result.reason!), audience),
        );
        return;
      }
      settleOperationFeedback(feedbackToken, null);
      await refreshCommittedView();
    } catch (error) {
      await refreshSnapshot().catch(() => undefined);
      settleOperationFeedback(
        feedbackToken,
        attentionStatus("slash.catalog_refresh_failed", audience, {
          diagnostic: errorText(error),
        }),
        snapshot.securityEpoch,
      );
    } finally {
      composerCatalogRefreshPending.current.delete(key);
    }
  }
  // The new task's starter card puts a prompt in the draft (App had it).
  function applyStarterPrompt(prompt: string) {
    const current = composerDraftRef.current;
    const blocked =
      composerLocked ||
      !newTaskDraftActive ||
      Boolean(handoff) ||
      current.kind === "skill";
    if (blocked) {
      return false;
    }
    const next = {
      ...current,
      text: withGoalWords(current.text, prompt),
    };
    composerDraftRef.current = next;
    updateComposerDraft(next);
    return true;
  }
  // Skills' "Use Skill": the Skill goes into the unscoped new task's
  // draft, which then opens (App had it).
  function startWithSkill(
    asset: SkillManagementView["assets"][number],
    catalog: SkillCatalogView,
  ): SkillStartResult {
    if (bridgeUnavailable) return "connection_unavailable";
    const draft = newTaskDrafts.getDraft(unscopedNewTaskDraftId);
    const candidate = resolveSlashCandidates({
      input: {
        query: asset.invocationName,
        tail: composerDraftText(draft),
        explicitSkill: true,
      },
      commands: [],
      catalog,
      skillsOnly: true,
    }).find(
      (item) =>
        item.kind === "skill" && item.skillPolicyKey === asset.skillPolicyKey,
    );
    if (!candidate || candidate.kind !== "skill" || !candidate.enabled)
      return "skill_unavailable";
    const next = draftWithSkillCandidate(draft, candidate);
    if (!composerDraftWithinLimits(next)) return "draft_too_large";
    newTaskDrafts.setDraft(unscopedNewTaskDraftId, next);
    input.openNewTaskDraft();
    return "opened";
  }
  /**
   * Knowledge's "Use in a chat": `prompt` goes before what the unscoped new
   * task's draft says, and the draft opens for the person to go on.
   */
  async function startWithPrompt(prompt: string) {
    if (bridgeUnavailable) return;
    const draft = await newTaskDrafts.loadDraft(unscopedNewTaskDraftId);
    // A Skill's draft has no message to begin, and one that begins so
    // already needs no more: it only opens.
    const words =
      draft.kind === "skill" ? null : (goalWords(draft.text) ?? draft.text);
    if (draft.kind !== "skill" && words !== null && !words.startsWith(prompt))
      newTaskDrafts.setDraft(unscopedNewTaskDraftId, {
        ...draft,
        text: withGoalWords(draft.text, prompt + words),
      });
    input.openNewTaskDraft();
  }
  /** Pauses the shown Task's goal, goes on with it, or ends it. */
  async function controlGoal(action: GoalAction): Promise<boolean> {
    if (!activeTask || newTaskDraftActive || bridgeUnavailable) return false;
    try {
      return await client.tasks.controlGoal(activeTask.id, action);
    } catch {
      return false;
    }
  }
  function runSlashCommand(command: Exclude<SlashCommandName, "goal">) {
    switch (command) {
      case "new":
        input.slash.newTask();
        return;
      case "compact":
        input.slash.compact();
        return;
    }
  }
  const composerLocked = Boolean(
    handoffLocked ||
    // The stored draft is still on its way: editing now would replace it.
    !(newTaskDraftActive ? newTaskDrafts.ready : taskDrafts.ready) ||
    (selectedTaskSummary &&
      (selectedTaskSummary.archived ||
        selectedTaskSummary.deletionStatus === "deleting" ||
        selectedTaskSummary.lifecycle === "closing")),
  );
  /** Whether the shown Task's draft can be written, quotes included. */
  const quotesAvailable =
    taskCanCompose && !newTaskDraftActive && !composerLocked;
  const quotes = useComposerQuotes({
    drafts: input.drafts,
    textarea: composer,
  });
  const fileReferenceAudience = attachmentAudience.current;
  const fileReferenceAllowed =
    taskCanCompose &&
    !newTaskDraftActive &&
    snapshot.capabilities.attachments.enabled;
  async function chooseConversationFile(
    file: ConversationFile,
    detail: string,
    signal?: AbortSignal,
  ): Promise<FileReferenceResult> {
    const current = taskDraftActionContext.current;
    if (
      signal?.aborted ||
      !input.conversationFileReferable(file, {
        allowed: current.allowed,
        task: current.task,
        workspaces: current.workspaces,
        current: current.audience === fileReferenceAudience,
        scope: composerDraftScopeRef.current,
      })
    )
      return "edit_unavailable";
    const reports = attachmentErrorReports.current;
    if (!(await addAttachments(file.source, { file, detail }, signal)))
      // One place says why: the Composer, when it has already shown the
      // reason the attachment could not be added.
      return signal?.aborted
        ? "cancelled"
        : attachmentErrorReports.current !== reports
          ? "edit_reported"
          : "edit_unavailable";
    window.requestAnimationFrame(() => {
      if (
        taskDraftActionContext.current.audience === fileReferenceAudience &&
        taskDraftActionContext.current.allowed
      )
        composer.current?.focus();
    });
    return "edit_prepared";
  }
  function prepareFileReference(
    target: FileTarget,
    path: string,
    signal?: AbortSignal,
  ) {
    return chooseConversationFile(
      workspaceConversationFile(target, path),
      path,
      signal,
    );
  }
  returnFileRef.current = (file) => chooseConversationFile(file, file.name);
  const prepareFileReferenceRef = useRef(prepareFileReference);
  prepareFileReferenceRef.current = prepareFileReference;
  /** Sends the draft; `delivery` is the user's choice while a Run runs. */
  async function submitRun(delivery: InputDelivery = "next_run") {
    if (
      !canSubmit ||
      attachmentBusyRef.current ||
      attachmentRemoval.current.busy
    )
      return;
    const drafted = composerDraftRef.current;
    const submitted = handoffInput(
      reconcileSkillDraft(drafted, skillCatalog),
      handoff
        ? newTaskDrafts.originalMessage(handoffDraftKey(handoff.operationId))
        : undefined,
    );
    if (!submitted) return;
    const runInput = composerDraftToRunInput(submitted);
    if (!runInput || referenceCheck.current) return;
    if (submitted.kind === "multimodal") {
      const targets = submitted.attachments.flatMap((a) =>
        a.reference?.target ? [a.reference.target] : [],
      );
      if (targets.length) {
        const controller = new AbortController();
        const audience = attachmentAudience.current;
        const current = () =>
          !controller.signal.aborted &&
          audience === attachmentAudience.current &&
          taskDraftActionContext.current.allowed &&
          composerDraftRef.current === drafted &&
          !attachmentBusyRef.current &&
          !attachmentRemoval.current.busy;
        referenceCheck.current = controller;
        setCheckingReferences(true);
        try {
          for (const target of targets) {
            const result = await client.files.action(
              target,
              "check_current",
              controller.signal,
            );
            if (!current()) return;
            if (result !== "ready") {
              setAttachmentError(
                result === "changed" ? "file_changed" : "reference_unavailable",
              );
              return;
            }
          }
        } catch {
          if (current()) setAttachmentError("reference_unavailable");
          return;
        } finally {
          referenceCheck.current = null;
          setCheckingReferences(false);
        }
      }
    }
    const scope = composerDraftScope;
    const generation = bridgeGenerationRef.current;
    const operationId = newComposerOperationId();
    const draftId = newTaskDraftId;
    let taskId = !newTaskDraftActive ? (activeTask?.id ?? null) : null;
    if (handoff) {
      const created = await handoffState.create({
        input: runInput,
        scope,
        generation,
        workspace: composerWorkspace,
        intent: newTaskModelState.intent,
        approvalMode: newTaskApprovalMode,
      });
      if (created === null) return;
      taskId = created;
    }
    await submission.send({
      scope,
      generation,
      operationId,
      draftId,
      taskId,
      submitted,
      input: runInput,
      workspace: composerWorkspace,
      intent: newTaskModelState.intent,
      approvalMode: newTaskApprovalMode,
      delivery,
      releaseRejectedDraftAttachments,
    });
  }
  // Readies the new task's draft of a project before it shows: what the
  // handoff, the draft's choices and its submission keep (navigation opens
  // it, app/navigation.ts).
  const prepareNewTaskDraft = useCallback(
    (projectId: string | null) => {
      setHandoffId(null);
      setHandoffNotice(null);
      setNewTaskApprovalOverride(null);
      setNewTaskRequestedModel(null);
      const projectKey = projectId ?? unscopedNewTaskDraftId;
      const instance = submissionInstance(projectKey);
      const key = `${bridgeGenerationRef.current}:new-task:${projectKey}:${instance}`;
      const session = submissionSessions.current.get(key);
      if (session?.creationUnknown) {
        releaseNewTaskSubmission(key);
      }
      if (
        (!session || session.creationUnknown) &&
        projectId !== null &&
        newTaskDraftId === unscopedNewTaskDraftId &&
        !submissionSessions.current.has(
          `${bridgeGenerationRef.current}:${composerDraftScopeRef.current}`,
        )
      ) {
        if (
          newTaskDrafts.moveDraft(newTaskDraftId, projectKey) ===
          "preserve_both"
        )
          reportDraftPreserved(projectKey);
      }
      if (!session?.targetTaskId) return null;
      submission.keepDraftFor(session.targetTaskId, projectKey);
      return session.targetTaskId;
    },
    // The draft store's move stays the same for a store.
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [newTaskDrafts.moveDraft, newTaskDraftId],
  );
  /**
   * The acceptance hub's step once the reducer is about to take `next`: the
   * drafts of Tasks it no longer lists go, except those a creation keeps,
   * then the submission lets go of what `next` settles.
   */
  function acceptListed(next: AppSnapshot) {
    const projectedTaskIds = next.taskIndex.map((task) => task.id);
    pruneDrafts([...projectedTaskIds, ...submission.retainedTaskIds()]);
    submission.snapshotListed(next, projectedTaskIds);
  }
  const slashCommands: SlashCommandState[] = resolveSlashCommandStates({
    newTaskDraftActive,
    bridgeUnavailable,
    taskMutationDisabled,
    task: activeTask,
  });
  const historyTaskId = newTaskDraftActive ? null : activeTask?.id;
  function composerHistoryIsCurrent() {
    const latest = snapshotStore.get();
    return Boolean(
      historyTaskId &&
      !isTaskIsolated(historyTaskId) &&
      composerDraftScopeRef.current === composerDraftScope &&
      bridgeGenerationRef.current === bridgeGeneration &&
      latest?.securityEpoch === snapshot.securityEpoch &&
      latest?.historyEpoch === snapshot.historyEpoch &&
      latest?.taskIndex.some(
        (task) =>
          task.id === historyTaskId &&
          !task.archived &&
          task.lifecycle === "open" &&
          task.deletionStatus !== "deleting",
      ),
    );
  }
  const composerInputHistory =
    historyTaskId && !bridgeUnavailable
      ? {
          currentDraft: () =>
            composerHistoryIsCurrent()
              ? taskDrafts.currentDraft(historyTaskId)
              : null,
          commitDraft: (draft: ComposerDraft) =>
            composerHistoryIsCurrent() &&
            taskDrafts.commitDraft(historyTaskId, draft),
          load: () => {
            const initial = snapshotStore.get();
            const draft = taskDrafts.currentDraft(historyTaskId);
            if (!initial || !draft)
              return Promise.reject(new Error("Input history unavailable"));
            return inputHistoryReader.load(
              initial,
              historyTaskId,
              (scope) => client.fetchSnapshot(scope),
              () =>
                composerHistoryIsCurrent() &&
                taskDrafts.currentDraft(historyTaskId) === draft,
            );
          },
        }
      : undefined;
  return {
    projects,
    taskIdentityPending,
    handoffLocked,
    attachmentInputMode,
    newTaskApprovalOverride,
    setNewTaskApprovalOverride,
    newTaskRequestedModel,
    setNewTaskRequestedModel,
    newTaskApprovalMode,
    composer,
    composerModelTrigger,
    inputHistoryReader,
    attachmentAudience,
    taskCanCompose,
    taskOperationInFlight,
    choosingModel: taskOperation.pending,
    taskDraftAction,
    taskDraftActionContext,
    attachmentView,
    attachmentRemoving,
    attachmentRemoval,
    attachmentBusy,
    referenceCheck,
    checkingReferences,
    setCheckingReferences,
    attachmentError,
    setAttachmentError,
    attachmentBusyRef,
    attachmentOperation,
    loadAttachmentThumbnail,
    loadAttachmentPreview,
    releaseRejectedDraftAttachments,
    addAttachments,
    removeAttachment,
    pruneDrafts,
    skillCatalog,
    currentComposerDraft,
    outgoingDraft,
    newTaskModelState,
    canSubmit,
    inputDisabledReason,
    taskModelState,
    modelOptions,
    selectedModelId,
    composerModelOption,
    attachmentModelWarning,
    selectedModelLabel,
    taskModelLabel,
    selectModelForTask,
    forgetReturnedForModel,
    beginDraftContextChange,
    reportDraftPreserved,
    retireUnknownDraftSubmission,
    chooseWorkspaceForDraft,
    setDraftWorkspaceById,
    queueAction,
    returnTurnStart,
    /** The draft a queued message would give back to an edit. */
    queuedMessageDraft: (message: QueuedMessage) =>
      composerDraftFromRunInput(message.input),
    refreshComposerSkillCatalog,
    runSlashCommand,
    controlGoal,
    applyStarterPrompt,
    startWithSkill,
    startWithPrompt,
    fileReferenceAllowed,
    quotesAvailable,
    addQuotes: quotes.add,
    quoteNotice: quotes.notice,
    chooseConversationFile,
    prepareFileReferenceRef,
    slashCommands,
    composerInputHistory,
    composerLocked,
    submitRun,
    prepareNewTaskDraft,
    /** Leaves the handoff's draft for another (navigation). */
    leaveHandoff: handoffState.leave,
    acceptListed,
    submission,
    handoff: handoffState,
  };
}

export type Composer = ReturnType<typeof useComposer>;
