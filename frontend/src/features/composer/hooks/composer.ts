import { useEffect, useMemo, useRef, useState } from "react";
import type {
  AppSnapshot,
  ApprovalMode,
  ModelRef,
  RunInputSkillView,
  RunInputView,
  SendInputReason,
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
import type { WireOriginalMessage } from "../../../contracts/drafts.ts";
import type { BridgeClient } from "../../../services/client.ts";
import type { TaskSubmissionSession } from "../submitTaskInstruction.ts";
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
  quietStatus,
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
import { useStore } from "../../../stores/react/use-store.ts";
import {
  orderedProjects,
  pendingInputContinuation,
} from "../../../stores/selectors.ts";
import { snapshotStore } from "../../../stores/snapshot.ts";
import {
  workspaceConversationFile,
  type ConversationFile,
} from "../conversation-files.ts";
import {
  appendHandoffQuote,
  prepareRetryDraft,
  unscopedNewTaskDraftId,
} from "../drafts.ts";
import { createTaskInputHistoryReader } from "../input-history.ts";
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
import { maxLocalTaskSubmissions } from "../submitTaskInstruction.ts";
import { taskModelSelectionState } from "../task-model-selection.ts";
import { automaticWorkspaceOptionId } from "../WorkspaceContextSelector.tsx";
import {
  useComposerAttachments,
  type DraftAudience,
  type LocalDraftRecord,
} from "./attachments.ts";
import type { ComposerDrafts } from "./drafts.ts";

/** What starting a new task with a Skill came to (skills' `SkillUseResult`). */
export type SkillStartResult =
  "opened" | "skill_unavailable" | "draft_too_large" | "connection_unavailable";

/**
 * The Host requests the Composer sends itself (D13): the shown Task's model
 * choice, the refresh of its Skill catalog, and the reads of the Task's
 * earlier messages for the input history.
 */
type ComposerHost = {
  tasks: Pick<BridgeClient["tasks"], "selectModel">;
  workspaces: Pick<BridgeClient["workspaces"], "refreshSkillCatalog">;
  skills: Pick<BridgeClient["skills"], "refreshCatalog">;
} & Pick<BridgeClient, "fetchSnapshot">;

function errorText(error: unknown) {
  return error instanceof Error ? error.message : String(error);
}

type MutationReason =
  TaskCreateReason | SendInputReason | TaskModelSelectionReason;
function mutationReasonMessageId(reason: MutationReason): MessageId {
  return `mutation.reason.${reason}`;
}

/** The text a draft sends, with a handoff's quote when the person keeps it. */
function handoffInput(
  draft: ComposerDraft,
  originalMessage?: WireOriginalMessage,
) {
  if (!originalMessage?.included) return draft;
  const result = appendHandoffQuote(draft, originalMessage.quote);
  return result.kind === "prepared" ? result.draft : null;
}

/** What a file menu's reference into the draft came to. */
type FileReferenceResult =
  "edit_prepared" | "cancelled" | "edit_reported" | "edit_unavailable";

/**
 * The command bar's operation feedback, as the Composer writes it. The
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
  /** The slash commands that act elsewhere: a new task, the compaction. */
  slash: { newTask(): void; compact(): void };
  /** Opens the unscoped new task's draft (App's navigation). */
  openNewTaskDraft(): void;
  /**
   * What the submission knows, in the App until it moves here (PR 15): the
   * local records, whether this scope is creating its Task, and its
   * sessions.
   */
  submission: {
    localSubmissionCount: number;
    taskIdentityPending: boolean;
    session(key: string): TaskSubmissionSession | undefined;
    /** Lets go of a new task's creation whose outcome is unknown. */
    release(key: string): void;
    instance(draftId: string): number;
    records: {
      current(): readonly LocalDraftRecord[];
      stripAttachments(operationIds: ReadonlySet<string>): void;
    };
  };
  /**
   * The inbox handoff shown in the new task's draft, in the App until it
   * moves here (PR 15).
   */
  handoff: {
    /** Its draft slot, whose quote the send adds, while one shows. */
    draftId: string | null;
    /** The model the handoff's record keeps. */
    model: ModelRef | null;
    /** A creation is in flight or its outcome is unknown. */
    locked: boolean;
    /** The draft cannot be sent until the handoff is settled. */
    blocksSubmission: boolean;
  };
};

/**
 * The Composer (plan §10.19): what the next message is, which model and
 * approval mode it goes with, the files it holds, whether it can be sent,
 * and the commands it runs itself — the shown Task's model choice, its
 * directory, its Skill catalog refresh, the input history and a Run's input
 * put back into it. The App holds the one instance; the submission, the
 * stop and the handoff still live in the App and meet it through `input`.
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
    submission,
    handoff,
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
  } = input.drafts;
  const { localSubmissionCount, taskIdentityPending } = submission;
  const handoffLocked = handoff.locked;
  const handoffBlocksSubmission = handoff.blocksSubmission;
  const workspaceChoices = input.workspaceChoices;
  const { t } = useI18n();
  const client: ComposerHost = useHostClient();
  const {
    generation: bridgeGeneration,
    unavailable: bridgeUnavailable,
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
  // The shown Task's model choice holds `task:<id>` (plan §6, D4), one at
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
  const inputContinuation = pendingInputContinuation(activeTask);
  const taskCanCompose =
    newTaskDraftActive || Boolean(activeTask?.inputAcceptance.available);
  const taskOperationInFlight = Boolean(
    activeTask?.activeOperation ||
    inputContinuation ||
    activeTask?.inputSubmissions.some((input) => input.state === "waiting"),
  );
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
    handoff.draftId
      ? newTaskDrafts.originalMessage(handoff.draftId)
      : undefined,
  );
  const composerRunInput =
    outgoingDraft && composerDraftToRunInput(outgoingDraft);
  const newTaskModelState = newTaskModelSelectionState(
    snapshot.models,
    handoff.model ?? newTaskRequestedModel,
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
    // Held under the Task's key; what the choice does after its answer is
    // as it was, until the Composer's model props move (PR 15).
    await taskOperation.run(() => sendTaskModelChoice(task, option), {
      key: `task:${task.id}`,
    });
  }
  async function sendTaskModelChoice(
    task: NonNullable<typeof activeTask>,
    option: (typeof taskModelState.options)[number],
  ) {
    const feedbackToken = beginOperationFeedback(`task-model:${task.id}`, {
      scope: "task",
      taskId: task.id,
    });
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
    const session = submission.session(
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
    const targetScope = `new-task:${targetId}:${submission.instance(targetId)}`;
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
    const session = submission.session(key);
    if (session?.creationUnknown && newTaskDraftId) {
      submission.release(key);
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
  // The messages an accepted edit dropped from the queue come back to the
  // Task's draft (the Run reads them before its edit, features/tasks).
  function restoreQueuedDraftText(taskId: string, queued: readonly string[]) {
    if (queued.length === 0) return;
    const draft = taskDrafts.getDraft(taskId);
    // An attachment or Skill draft is the user's own composition, so recovered
    // text never replaces it.
    if (draft.kind !== "text") return;
    const parts = [...queued, draft.text].filter(
      (part) => part.trim().length !== 0,
    );
    // The composer holds a bounded draft, so the oldest recovered messages
    // give way to the newest instead of the draft refusing to hold anything.
    for (let start = 0; start < parts.length; start++) {
      const candidate: ComposerDraft = {
        kind: "text",
        text: parts.slice(start).join("\n\n"),
      };
      if (!composerDraftWithinLimits(candidate)) continue;
      if (candidate.text !== draft.text) taskDrafts.setDraft(taskId, candidate);
      return;
    }
  }

  function composerDraftFromRunInput(
    input: RunInputView,
  ): ComposerDraft | null {
    if (input.redacted) return null;
    if (input.kind === "text") return { kind: "text", text: input.text };
    // The attachments were consumed by the Run: their files are chosen again,
    // and a selected Skill comes back as a Skill draft holding the text.
    if (input.kind === "multimodal")
      return input.skill
        ? {
            kind: "skill",
            ...skillSelectionFromRunInput(input.skill),
            argumentValues: input.text ? [input.text] : [],
            attachmentsReloadRequired: true,
          }
        : {
            kind: "text",
            text: input.text ?? "",
            attachmentsReloadRequired: true,
          };
    return {
      kind: "skill",
      ...skillSelectionFromRunInput(input),
      argumentValues: input.argumentValues,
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
      handoff.draftId !== null ||
      current.kind === "skill";
    if (blocked) {
      return false;
    }
    const next = {
      ...current,
      text: prompt,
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
  function runSlashCommand(command: SlashCommandName) {
    switch (command) {
      case "new":
        input.slash.newTask();
        return;
      case "compact":
        input.slash.compact();
        return;
    }
  }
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
  const prepareFileReferenceRef = useRef(prepareFileReference);
  prepareFileReferenceRef.current = prepareFileReference;
  function prepareRetry(input: RunInputView, taskId: string, runId: string) {
    const current = taskDraftActionContext.current;
    const task = current.task;
    const run = task?.runs.at(-1);
    if (
      !current.allowed ||
      !current.prepareRunInput ||
      task?.id !== taskId ||
      composerDraftScopeRef.current !== `task:${taskId}` ||
      run?.id !== runId ||
      run.input !== input ||
      !run.terminal?.feedback.offerInputPreparation ||
      input.redacted
    )
      return;
    const draft = composerDraftRef.current;
    const audience = current.audience;
    const focusPreparedInput = () =>
      window.requestAnimationFrame(() => {
        if (attachmentAudience.current === audience) composer.current?.focus();
      });
    if (input.kind === "skill") {
      if (composerDraftHasContent(draft)) {
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.draft_preserved", {
            scope: "task",
            taskId,
          }),
        );
      } else {
        const reusable = composerDraftFromRunInput(input);
        if (reusable) {
          updateComposerDraft(reusable);
          observeLocalFeedback(
            `prepare-retry:${taskId}`,
            quietStatus("run.retry_prepared", {
              scope: "task",
              taskId,
            }),
          );
        } else {
          observeLocalFeedback(
            `prepare-retry:${taskId}`,
            attentionStatus("mutation.reason.stale_catalog", {
              scope: "task",
              taskId,
            }),
          );
        }
      }
      focusPreparedInput();
      return;
    }
    if (input.kind === "multimodal") {
      if (composerDraftHasContent(draft)) {
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.draft_preserved", {
            scope: "task",
            taskId,
          }),
        );
      } else {
        const reusable = composerDraftFromRunInput(input);
        if (reusable) updateComposerDraft(reusable);
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.retry_prepared", {
            scope: "task",
            taskId,
          }),
        );
      }
      focusPreparedInput();
      return;
    }
    const prepared = prepareRetryDraft(draft, input.text);
    switch (prepared.kind) {
      case "prepared":
        updateComposerDraft(prepared.draft);
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.retry_prepared", {
            scope: "task",
            taskId,
          }),
        );
        break;
      case "preserved":
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          quietStatus("run.draft_preserved", {
            scope: "task",
            taskId,
          }),
        );
        break;
      case "too_long":
        observeLocalFeedback(
          `prepare-retry:${taskId}`,
          attentionStatus("run.retry_too_long", {
            scope: "task",
            taskId,
          }),
        );
        break;
    }
    focusPreparedInput();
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
  const composerLocked = Boolean(
    handoffLocked ||
    // The stored draft is still on its way: editing now would replace it.
    !(newTaskDraftActive ? newTaskDrafts.ready : taskDrafts.ready) ||
    (selectedTaskSummary &&
      (selectedTaskSummary.archived ||
        selectedTaskSummary.deletionStatus === "deleting" ||
        selectedTaskSummary.lifecycle === "closing")),
  );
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
    beginDraftContextChange,
    reportDraftPreserved,
    retireUnknownDraftSubmission,
    chooseWorkspaceForDraft,
    setDraftWorkspaceById,
    restoreQueuedDraftText,
    refreshComposerSkillCatalog,
    runSlashCommand,
    applyStarterPrompt,
    startWithSkill,
    fileReferenceAllowed,
    chooseConversationFile,
    prepareFileReferenceRef,
    prepareRetry,
    slashCommands,
    composerInputHistory,
    composerLocked,
  };
}

export type Composer = ReturnType<typeof useComposer>;
