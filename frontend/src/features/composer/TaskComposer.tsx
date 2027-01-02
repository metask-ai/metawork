import { useEffect, useState, type ReactNode } from "react";
import type {
  AppSnapshot,
  ReasoningEffort,
  TaskView,
  modelInputBlockers,
} from "../../contracts/contracts.ts";
import { goalTagText } from "../../contracts/goal-command.ts";
import { Button } from "../../components/ui/button.tsx";
import { FeedbackNotice } from "../../components/ui/FeedbackNotice.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { useHostCommandPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { inboxMessageBody } from "../../stores/handoff-drafts.ts";
import { navigationStore } from "../../stores/navigation.ts";
import { useNavigationActions } from "../../stores/react/navigation.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { ComposerFooter } from "./ComposerFooter.tsx";
import { ContextUsage } from "./ContextUsage.tsx";
import type { ConversationFile } from "./conversation-files.ts";
import { composerDraftUnsent, type ComposerAttachment } from "./slash.ts";
import type { Composer } from "./hooks/composer.ts";
import type { ComposerDrafts } from "./hooks/drafts.ts";
import { useModelMenu } from "./hooks/model-menu.ts";
import type { MembershipPage, ModelMenuActions } from "./ModelSelector.tsx";
import { automaticWorkspaceOptionId } from "./WorkspaceContextSelector.tsx";
import { goalContinuation, GoalLine, type GoalAction } from "./GoalLine.tsx";
import { MessageQueue } from "./MessageQueue.tsx";
import {
  firstInsertableQueuedMessage,
  queuedMessages,
} from "./message-queue.ts";

/**
 * How long a model or effort choice is under way before the composer says so:
 * most are over sooner and pass unseen. Renderer tests shorten it.
 */
export const modelChangeTiming = { delayMs: 500 };

/** Whether `taskId`'s choice has been under way long enough to be told. */
function useModelChangeShown(taskId: string | null): boolean {
  const [shown, setShown] = useState<string | null>(null);
  useEffect(() => {
    if (taskId === null) return;
    const timer = window.setTimeout(
      () => setShown(taskId),
      modelChangeTiming.delayMs,
    );
    return () => {
      window.clearTimeout(timer);
      setShown(null);
    };
  }, [taskId]);
  return taskId !== null && shown === taskId;
}

function modelInputBlockerMessageId(
  blocker: (typeof modelInputBlockers)[number],
): MessageId {
  return `mutation.reason.${blocker}`;
}

/**
 * The Composer as the workbench shows it: the notices over
 * it, the Task's context and the Composer itself, over `useComposer`. What
 * other features give it comes from the App: the approval mode menu, the
 * model setup notice and menu actions, the Skill catalog's read failure,
 * the reasoning effort, the media viewer, the conversation files, the Run's
 * earlier history and Session close retry.
 */
export function TaskComposer({
  composer: state,
  drafts,
  task: activeTask,
  snapshot,
  newTaskDraftActive,
  approvalModeControl,
  modelSetup,
  modelNotice,
  connectionNotice,
  modelMenuActions,
  membership,
  skillReadFailure,
  reasoningEffort,
  conversationFiles,
  earlierFiles,
  sharedInputPlaceholder,
  snapshotReceivedAt,
  onRecoverRun,
  onRetrySessionClose,
  onRetryModelsCatalog,
  onOpenAttachment,
  onDismissFeedback,
}: {
  composer: Composer;
  drafts: ComposerDrafts;
  /** The Task shown in the workbench, if any. */
  task: TaskView | null;
  /** The snapshot the App renders. */
  snapshot: AppSnapshot;
  newTaskDraftActive: boolean;
  approvalModeControl: ReactNode;
  /** The model setup's say on the model menu (models). */
  modelSetup: { unconfigured: boolean; title?: string };
  modelNotice: ReactNode;
  /** The connection's notice, which stands in for the model's while shown. */
  connectionNotice?: ReactNode;
  modelMenuActions?: ModelMenuActions;
  /** The VIP levels' page, opened by the account (features/account). */
  membership?: MembershipPage;
  skillReadFailure: ReactNode;
  reasoningEffort: {
    pending: boolean;
    select(
      option: Composer["composerModelOption"],
      effort: ReasoningEffort,
      /** The Task it is chosen in; null for the new Tasks to come. */
      taskId: string | null,
    ): void;
  };
  /** The files of the conversation and its workspace (app layer). */
  conversationFiles: () => ConversationFile[];
  /** The Run's earlier history, for the files it holds. */
  earlierFiles: { load?: () => void; loading: boolean };
  /** What the input says while another application has the conversation. */
  sharedInputPlaceholder?: (task: TaskView | null) => string | undefined;
  /** When the App got the snapshot, on the clock of `performance.now`. */
  snapshotReceivedAt: number | null;
  /** Takes up an ended turn again, as its own card does (features/tasks):
   * `text` is the message of a continuation, and null for a retry. */
  onRecoverRun(taskId: string, runId: string, text: string | null): void;
  onRetrySessionClose(taskId: string, bindingEpoch: string): void;
  onRetryModelsCatalog(): void;
  onOpenAttachment(
    attachment: ComposerAttachment,
    opener: HTMLButtonElement,
  ): void;
  onDismissFeedback(key: string, cycle: number): void;
}) {
  const { t } = useI18n();
  const navigation = useNavigationActions();
  const { generation: bridgeGeneration, unavailable: bridgeUnavailable } =
    useHostSession();
  const {
    place: { route, settingsOpen, searchOpen },
  } = useStore(navigationStore);
  const statuses = useStore(feedbackStore);
  const workspaceChoosing = useHostCommandPending("workspace.choose");
  const modelsConfiguring = useHostCommandPending("models.configuration");
  const appMutationDisabled = bridgeUnavailable;
  const {
    composerDraftScope,
    composerWorkspace,
    composerWorkspaceTitle,
    draftDirectoryId,
    updateComposerDraft,
  } = drafts;
  const {
    projects,
    taskIdentityPending,
    handoffLocked,
    attachmentInputMode,
    newTaskRequestedModel,
    setNewTaskRequestedModel,
    composer,
    composerModelTrigger,
    taskCanCompose,
    taskOperationInFlight,
    choosingModel,
    attachmentView,
    attachmentRemoving,
    attachmentBusy,
    attachmentError,
    quoteNotice,
    attachmentOperation,
    loadAttachmentThumbnail,
    addAttachments,
    removeAttachment,
    skillCatalog,
    currentComposerDraft,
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
    retireUnknownDraftSubmission,
    chooseWorkspaceForDraft,
    setDraftWorkspaceById,
    refreshComposerSkillCatalog,
    runSlashCommand,
    controlGoal,
    fileReferenceAllowed,
    chooseConversationFile,
    slashCommands,
    composerInputHistory,
    composerLocked,
    outgoingDraft,
    submitRun,
    queueAction,
    queuedMessageDraft,
    submission,
    handoff: handoffState,
  } = state;
  const modelMenu = useModelMenu(modelOptions, snapshot.account.accountId);
  const shownTaskId = newTaskDraftActive ? null : (activeTask?.id ?? null);
  // Under the Task's key: a choice made for another Task is not this one's.
  const taskCommandPending = useHostCommandPending(`task:${shownTaskId ?? ""}`);
  const modelChoicePending =
    taskCommandPending && (choosingModel || reasoningEffort.pending);
  const modelChanging = useModelChangeShown(
    modelChoicePending ? shownTaskId : null,
  );

  function modelContextTitle(): string | undefined {
    if (modelSetup.title !== undefined) return modelSetup.title;
    if (modelChanging) return t("task.model.changing");
    if (
      newTaskDraftActive &&
      newTaskRequestedModel !== null &&
      !newTaskModelState.valid
    )
      return t("settings.new_task_model_invalid");
    if (activeTask?.modelIntent?.state === "outcome_unknown")
      return t("mutation.reason.persistence_outcome_unknown");
    if (newTaskDraftActive) return undefined;
    switch (activeTask?.modelSelectionAvailability) {
      case "available":
        if (modelOptions.length === 0)
          return t("settings.task_model_catalog_unavailable");
        return composerModelOption?.vipLock
          ? t("settings.task_model_locked")
          : undefined;
      case "catalog_loading":
        return t("settings.task_model_catalog_loading");
      case "catalog_unavailable":
        return t("settings.task_model_catalog_unavailable");
      default:
        return t("settings.task_model_task_unavailable");
    }
  }

  const handoff = handoffState.current;
  const originalMessage = handoffState.originalMessage;
  const currentStopFeedback = submission.stopFeedback;
  const stopRequestPending = submission.stopRequestPending;
  const handoffStatus =
    handoffState.notice ??
    (handoff?.pendingWorkspace
      ? "handoff.pending"
      : !outgoingDraft
        ? "handoff.quote_failed"
        : handoff && !composerWorkspace
          ? "handoff.workdir"
          : null);
  const workspaceSelectionFeedback =
    statuses.entries[`workspace:selection:${composerDraftScope}`];
  const taskOperationFeedback = Object.values(statuses.entries).filter(
    (entry) =>
      entry &&
      !entry.key.startsWith("task:project:") &&
      // A Metask page a Run's card asked for answers on that card.
      !entry.key.startsWith("account:page:run:") &&
      entry.audience.scope === "task" &&
      entry.audience.taskId === activeTask?.id,
  );
  const composerCatalogFeedback =
    statuses.entries[`composer-catalog:${composerDraftScope}`];
  const modelsCatalogFeedback = statuses.entries["models:catalog"];
  const membershipFeedback = statuses.entries["account:membership:model-menu"];
  const queued =
    activeTask && !newTaskDraftActive ? queuedMessages(activeTask) : [];
  const shownGoal = (!newTaskDraftActive && activeTask?.goal) || null;
  const continuation =
    shownGoal && activeTask && !taskOperationInFlight
      ? goalContinuation(activeTask)
      : shownGoal?.resumable
        ? "round"
        : null;
  const onGoalControl = async (action: GoalAction) => {
    if (action !== "resume" || !continuation || continuation === "round")
      return controlGoal(action);
    if (activeTask)
      onRecoverRun(
        activeTask.id,
        continuation.runId,
        continuation.action === "retry" ? null : t("run.continue_message"),
      );
    return true;
  };
  /** The goal's words are written anew; sent, they replace it. */
  const editGoal = async () => {
    if (!shownGoal) return;
    // Meanwhile it goes no further, or nothing is changed.
    if (
      !shownGoal.pausing &&
      ["active", "files", "ask", "declined"].includes(shownGoal.state) &&
      !(await controlGoal("pause"))
    )
      return;
    // Another Task is shown by now, or something was written.
    if (
      drafts.composerDraftScopeRef.current !== composerDraftScope ||
      composerDraftUnsent(drafts.composerDraftRef.current)
    )
      return;
    updateComposerDraft({
      kind: "text",
      text: goalTagText + shownGoal.objective,
      quotes: [],
    });
    composer.current?.focus({ preventScroll: true });
  };
  const nextInsertableQueued = firstInsertableQueuedMessage(queued);
  const queueShortcutEnabled =
    !composerLocked && !(appMutationDisabled || workspaceChoosing);
  return (
    <>
      {activeTask?.sessionCloseRetryAvailable && (
        <div>
          <p className="projection-note" role="status">
            {t("input.session_close_failed")}
          </p>
          <Button
            type="button"
            size="sm"
            variant="secondary"
            disabled={bridgeUnavailable}
            onClick={() =>
              onRetrySessionClose(activeTask.id, activeTask.binding.epoch)
            }
          >
            {t("input.retry_session_close")}
          </Button>
        </div>
      )}
      {activeTask?.lifecycle === "open" && activeTask.modelInputBlocker && (
        <div>
          <p className="projection-note" role="status">
            {t(modelInputBlockerMessageId(activeTask.modelInputBlocker))}
          </p>
          {activeTask.modelInputBlocker === "models_catalog_failed" && (
            <Button
              type="button"
              size="sm"
              variant="secondary"
              disabled={bridgeUnavailable || modelsConfiguring}
              onClick={onRetryModelsCatalog}
            >
              {t("input.retry_models_catalog")}
            </Button>
          )}
        </div>
      )}
      {[
        ...taskOperationFeedback,
        composerCatalogFeedback,
        modelsCatalogFeedback,
        membershipFeedback,
      ].map((entry) =>
        entry && entry.tone !== "quiet" && !entry.dismissed ? (
          <FeedbackNotice
            tone={entry.tone}
            key={`${statuses.epoch}:${entry.key}:${entry.cycle}`}
            title={t(entry.id, entry.values)}
            detailsLabel={t("feedback.details")}
            dismissLabel={t("feedback.dismiss")}
            onDismiss={() => {
              onDismissFeedback(entry.key, entry.cycle);
              window.requestAnimationFrame(() => composer.current?.focus());
            }}
          />
        ) : null,
      )}
      {currentStopFeedback &&
        !(
          stopRequestPending &&
          currentStopFeedback.runId === activeTask?.currentRunId &&
          activeTask?.currentRunPhase
        ) && (
          <p className="projection-note task-stop-feedback" role="status">
            {t(
              currentStopFeedback.phase === "requesting" ||
                currentStopFeedback.phase === "awaiting"
                ? "run.activity.requesting_stop"
                : currentStopFeedback.phase === "failed"
                  ? "run.stop_failed"
                  : "run.stop_unconfirmed",
            )}
          </p>
        )}
      {handoffStatus && (
        <div className="inbox-handoff-row" role="status">
          {t(handoffStatus)}
          {handoff?.pendingWorkspace && (
            <Button
              size="sm"
              variant="secondary"
              disabled={handoffState.busy || bridgeUnavailable}
              onClick={() => void handoffState.reconcile()}
            >
              {t("handoff.check")}
            </Button>
          )}
        </div>
      )}
      {skillReadFailure}
      <ComposerFooter
        onOpenConnectors={() => navigation.openAppPage("mcp")}
        contextHeader={
          handoff && (
            <div className="composer-task-source">
              <span>{t("handoff.source_task")}</span>
              {handoff.title && (
                <span
                  className="composer-task-source-title"
                  title={handoff.title}
                >
                  {handoff.title}
                </span>
              )}
              <span>
                {t("inbox.item_number", { id: handoff.source.canonical })}
              </span>
              {originalMessage && (
                <label className="composer-source-quote">
                  <input
                    type="checkbox"
                    checked={originalMessage.included}
                    disabled={handoffLocked || !taskCanCompose}
                    onChange={(event) =>
                      handoffState.includeQuote(event.currentTarget.checked)
                    }
                  />
                  {t("handoff.quote")}
                </label>
              )}
            </div>
          )
        }
        sourceQuote={
          originalMessage?.included
            ? {
                text: inboxMessageBody(originalMessage.text),
                onRemove: () => handoffState.includeQuote(false),
              }
            : null
        }
        modelTriggerRef={composerModelTrigger}
        modelMenuActions={modelMenuActions}
        membership={membership}
        textareaRef={composer}
        sendDisabledReason={inputDisabledReason}
        approvalModeControl={approvalModeControl}
        contextUsage={
          activeTask && (
            <ContextUsage
              key={activeTask.id}
              context={activeTask.context}
              compact={slashCommands.find(
                (command) => command.name === "compact",
              )!}
              onCompact={() => runSlashCommand("compact")}
            />
          )
        }
        placeholder={
          newTaskDraftActive ? undefined : sharedInputPlaceholder?.(activeTask)
        }
        archived={Boolean(activeTask?.archived)}
        closing={activeTask?.lifecycle === "closing"}
        unavailable={Boolean(
          activeTask &&
          activeTask.lifecycle === "open" &&
          !activeTask.modelInputBlocker &&
          !activeTask.continuationAvailable &&
          (activeTask.continuationUnavailableReason !== "runtime_unavailable" ||
            !activeTask.inputAcceptance.available),
        )}
        unavailableReason={activeTask?.continuationUnavailableReason ?? null}
        draft={currentComposerDraft}
        draftScope={`${bridgeGeneration}:${snapshot.securityEpoch}:${snapshot.historyEpoch}:${composerDraftScope}`}
        inputHistory={composerInputHistory}
        referenceFiles={fileReferenceAllowed ? conversationFiles : undefined}
        onChooseReference={(file, detail) =>
          void chooseConversationFile(file, detail)
        }
        onLoadEarlierFiles={earlierFiles.load}
        loadingEarlierFiles={earlierFiles.loading}
        attachmentsEnabled={snapshot.capabilities.attachments.enabled}
        attachmentMaxFileBytes={snapshot.capabilities.attachments.maxFileBytes}
        attachmentBusy={attachmentBusy}
        pendingFiles={
          attachmentView === "adding" &&
          attachmentOperation.current?.scope === composerDraftScope
            ? attachmentOperation.current.pendingFiles
            : undefined
        }
        attachmentCancelling={attachmentView === "cancelling"}
        attachmentRemoving={attachmentRemoving}
        attachmentError={attachmentError}
        quoteNotice={quoteNotice}
        attachmentModelWarning={attachmentModelWarning}
        skillCatalog={skillCatalog}
        slashCommands={slashCommands}
        composeDisabled={composerLocked}
        attachmentActionsDisabled={bridgeUnavailable}
        canSubmit={canSubmit}
        runInFlight={Boolean(taskCanCompose && taskOperationInFlight)}
        accessRequired={Boolean(
          newTaskDraftActive &&
          composerWorkspace &&
          composerWorkspace.authorization !== "available" &&
          composerWorkspace.authorization !== "checking",
        )}
        workspaceLabel={
          composerWorkspace?.displayName || composerWorkspaceTitle
        }
        workspaceTitle={composerWorkspaceTitle}
        workspaceDiagnostic={composerCatalogFeedback?.diagnostic}
        workspaceNotice={
          workspaceSelectionFeedback?.tone === "attention" &&
          !workspaceSelectionFeedback.dismissed ? (
            <div
              className="composer-workspace-notice"
              key={workspaceSelectionFeedback.cycle}
            >
              <p>
                {t(
                  workspaceSelectionFeedback.id,
                  workspaceSelectionFeedback.values,
                )}
              </p>
              {workspaceSelectionFeedback.id !==
                "workspace.directory_capacity" &&
                workspaceSelectionFeedback.diagnostic && (
                  <details>
                    <summary>{t("feedback.details")}</summary>
                    <pre>{workspaceSelectionFeedback.diagnostic}</pre>
                  </details>
                )}
            </div>
          ) : undefined
        }
        workspaceOptions={[
          {
            id: automaticWorkspaceOptionId,
            label: t("workspace.automatic_directory"),
            triggerLabel: t("workspace.select"),
            authorization: "available" as const,
            disabled:
              Boolean(handoff) || !snapshot.capabilities.automaticWorkspaces,
          },
          ...projects.map((workspace) => ({
            path: workspace.redacted ? undefined : workspace.canonicalRoot,
            id: workspace.id,
            label: workspace.displayName || workspace.canonicalRoot,
            authorization: workspace.authorization,
          })),
        ]}
        selectedWorkspaceOptionId={
          newTaskDraftActive
            ? (draftDirectoryId ?? automaticWorkspaceOptionId)
            : ""
        }
        workspaceEditable={newTaskDraftActive}
        workspaceSelectionPending={taskIdentityPending || handoffLocked}
        modelLabel={
          newTaskDraftActive
            ? modelSetup.unconfigured && !newTaskModelState.selectedModelLabel
              ? t("model_setup.unconfigured")
              : selectedModelLabel
            : taskModelLabel || null
        }
        modelOptions={modelMenu.options}
        onModelMenuShownChange={modelMenu.onMenuShownChange}
        selectedModelId={selectedModelId}
        modelEditable={
          newTaskDraftActive
            ? newTaskModelState.editable &&
              !taskIdentityPending &&
              !handoffLocked
            : taskModelState.showsSelector
        }
        modelSelectionDisabled={
          handoffLocked ||
          bridgeUnavailable ||
          modelOptions.length === 0 ||
          (!newTaskDraftActive && !taskModelState.selectable)
        }
        modelSelectionPending={
          newTaskDraftActive
            ? modelOptions.length === 0 &&
              snapshot.models.operation === "refreshing_catalog"
            : taskModelState.pending || modelChanging
        }
        modelContextTitle={modelContextTitle()}
        modelNotice={modelNotice}
        connectionNotice={connectionNotice}
        actionDisabled={appMutationDisabled || workspaceChoosing}
        stopAction={
          taskOperationInFlight ||
          submission.currentSubmissionPending ||
          shownGoal?.state === "active"
            ? "run"
            : null
        }
        stopDisabled={submission.stopDisabled}
        goal={shownGoal}
        goalContinues={continuation !== null}
        onGoalControl={onGoalControl}
        queue={
          <>
            {shownGoal && (
              <GoalLine
                key={activeTask?.id}
                goal={shownGoal}
                since={
                  activeTask?.activeOperation?.kind === "run"
                    ? snapshotReceivedAt
                    : null
                }
                canContinue={continuation !== null}
                disabled={bridgeUnavailable || composerLocked}
                editable={
                  !composerDraftUnsent(currentComposerDraft) &&
                  !attachmentBusy &&
                  !submission.currentSubmissionPending
                }
                onControl={onGoalControl}
                onEdit={editGoal}
              />
            )}
            <MessageQueue
              messages={queued}
              sending={submission.queued}
              draft={currentComposerDraft}
              draftOf={queuedMessageDraft}
              shortcutEnabled={queueShortcutEnabled}
              historyUnconfirmed={
                snapshot.capabilities.taskHistoryPersistenceHealth ===
                "outcome_unknown"
              }
              onAction={(message, action) => {
                if (activeTask) void queueAction(activeTask, message, action);
              }}
            />
          </>
        }
        queueing={Boolean(
          activeTask && !newTaskDraftActive && taskOperationInFlight,
        )}
        onDraftChange={updateComposerDraft}
        onChooseAttachments={() => void addAttachments()}
        onDropFiles={(files) => {
          if (
            attachmentInputMode() === "file_bytes" &&
            route === "workbench" &&
            !settingsOpen &&
            !searchOpen
          )
            void addAttachments({ kind: "file_bytes", files });
        }}
        onPasteImages={(files) => {
          if (route === "workbench" && !settingsOpen && !searchOpen)
            void addAttachments({ kind: "file_bytes", files });
        }}
        onCancelAttachments={
          attachmentOperation.current && attachmentView === "adding"
            ? () => {
                const operation = attachmentOperation.current;
                if (!operation) return;
                operation.cancelled = true;
                void operation.add.cancel().catch(() => undefined);
              }
            : undefined
        }
        onRemoveAttachment={(token) =>
          void removeAttachment(token, modelChoicePending)
        }
        loadAttachmentThumbnail={loadAttachmentThumbnail}
        securityEpoch={snapshot.securityEpoch}
        onOpenAttachment={onOpenAttachment}
        onSubmit={(delivery) => void submitRun(delivery)}
        onInsertQueued={
          activeTask && nextInsertableQueued
            ? () => void queueAction(activeTask, nextInsertableQueued, "insert")
            : undefined
        }
        onStop={() => void submission.cancelRun()}
        onSlashCommand={runSlashCommand}
        onRefreshSkillCatalog={() => void refreshComposerSkillCatalog()}
        onConfirmAccess={() => void chooseWorkspaceForDraft()}
        onSelectWorkspace={(workspaceId) => setDraftWorkspaceById(workspaceId)}
        onSelectModel={(id) => {
          if (newTaskDraftActive) {
            const option = newTaskModelState.options.find(
              (candidate) => candidate.selectionId === id,
            );
            if (option && beginDraftContextChange()) {
              retireUnknownDraftSubmission();
              if (!handoffState.rememberModel(option.modelRef)) return;
              setNewTaskRequestedModel(option.modelRef);
            }
            return;
          }
          void selectModelForTask(id);
        }}
        reasoningEffortPending={reasoningEffort.pending}
        onSelectReasoningEffort={(effort) => {
          if (!newTaskDraftActive) forgetReturnedForModel();
          void reasoningEffort.select(
            composerModelOption,
            effort,
            newTaskDraftActive ? null : (activeTask?.id ?? null),
          );
        }}
      />
    </>
  );
}
