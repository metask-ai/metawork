import type { ReactNode } from "react";
import type {
  AppSnapshot,
  ModelRef,
  ReasoningEffort,
  TaskModelSelectionAvailability,
  TaskView,
  modelInputBlockers,
} from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { FeedbackNotice } from "../../components/ui/FeedbackNotice.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { useHostCommandPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { navigationStore } from "../../stores/navigation.ts";
import { useNavigationActions } from "../../stores/react/navigation.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { ComposerFooter } from "./ComposerFooter.tsx";
import { ConversationContext } from "./ConversationContext.tsx";
import type { ConversationFile } from "./conversation-files.ts";
import type { ComposerAttachment } from "./slash.ts";
import type { Composer } from "./hooks/composer.ts";
import type { ComposerDrafts } from "./hooks/drafts.ts";
import type { ModelMenuActions } from "./ModelSelector.tsx";
import { automaticWorkspaceOptionId } from "./WorkspaceContextSelector.tsx";

function taskModelSelectionMessageId(
  availability: TaskModelSelectionAvailability | undefined,
): MessageId {
  switch (availability) {
    case "available":
      return "settings.task_model_help";
    case "catalog_loading":
      return "settings.task_model_catalog_loading";
    case "catalog_unavailable":
      return "settings.task_model_catalog_unavailable";
    case "task_unavailable":
    default:
      return "settings.task_model_task_unavailable";
  }
}

function modelInputBlockerMessageId(
  blocker: (typeof modelInputBlockers)[number],
): MessageId {
  return `mutation.reason.${blocker}`;
}

/**
 * The Composer as the workbench shows it (plan §10.19): the notices over
 * it, the Task's context and the Composer itself, over `useComposer`. What
 * other features give it comes from the App: the approval mode menu, the
 * model setup notice and menu actions, the Skill catalog's read failure,
 * the reasoning effort, the media viewer, the conversation files, the Run's
 * earlier history and Session close retry. The submission, the stop and the
 * handoff come from the App too until they move here (PR 15).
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
  modelMenuActions,
  skillReadFailure,
  reasoningEffort,
  conversationFiles,
  earlierFiles,
  onRetrySessionClose,
  onRetryModelsCatalog,
  onOpenAttachment,
  onDismissFeedback,
  submit,
  stop,
  handoff,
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
  modelMenuActions?: ModelMenuActions;
  skillReadFailure: ReactNode;
  reasoningEffort: {
    pending: boolean;
    select(
      option: Composer["composerModelOption"],
      effort: ReasoningEffort,
    ): void;
  };
  /** The files of the conversation and its workspace (app layer). */
  conversationFiles: () => ConversationFile[];
  /** The Run's earlier history, for the files it holds. */
  earlierFiles: { load?: () => void; loading: boolean };
  onRetrySessionClose(taskId: string, bindingEpoch: string): void;
  onRetryModelsCatalog(): void;
  onOpenAttachment(
    attachment: ComposerAttachment,
    opener: HTMLButtonElement,
  ): void;
  onDismissFeedback(key: string, cycle: number): void;
  /** Sends the draft (the submission, in the App until PR 15). */
  submit(): void;
  /** The stop (in the App until PR 15). */
  stop: {
    action: "run" | null;
    disabled: boolean;
    onStop(): void;
    notice: ReactNode;
  };
  /** The inbox handoff shown in the draft (in the App until PR 15). */
  handoff: {
    shown: boolean;
    header: ReactNode;
    row: ReactNode;
    /** Writes a model into the handoff's record; false if it failed. */
    rememberModel(model: ModelRef): boolean;
  };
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
    attachmentView,
    attachmentRemoving,
    attachmentBusy,
    attachmentError,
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
    beginDraftContextChange,
    retireUnknownDraftSubmission,
    chooseWorkspaceForDraft,
    setDraftWorkspaceById,
    refreshComposerSkillCatalog,
    runSlashCommand,
    fileReferenceAllowed,
    chooseConversationFile,
    slashCommands,
    composerInputHistory,
    composerLocked,
  } = state;
  const workspaceSelectionFeedback =
    statuses.entries[`workspace:selection:${composerDraftScope}`];
  const taskOperationFeedback = Object.values(statuses.entries).filter(
    (entry) =>
      entry?.local &&
      !entry.key.startsWith("task:project:") &&
      entry.audience.scope === "task" &&
      entry.audience.taskId === activeTask?.id,
  );
  const composerCatalogFeedback =
    statuses.entries[`composer-catalog:${composerDraftScope}`];
  const modelsCatalogFeedback = statuses.entries["models:catalog"];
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
              disabled={bridgeUnavailable}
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
      ].map((entry) =>
        entry && entry.tone === "attention" && !entry.dismissed ? (
          <FeedbackNotice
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
      {stop.notice}
      {activeTask && (
        <ConversationContext key={activeTask.id} context={activeTask.context} />
      )}
      {handoff.row}
      {skillReadFailure}
      <ComposerFooter
        onOpenConnectors={() => navigation.openAppPage("mcp")}
        contextHeader={handoff.header}
        modelTriggerRef={composerModelTrigger}
        modelMenuActions={modelMenuActions}
        textareaRef={composer}
        sendDisabledReason={inputDisabledReason}
        approvalModeControl={approvalModeControl}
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
          composerWorkspace.authorization !== "available",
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
              handoff.shown || !snapshot.capabilities.automaticWorkspaces,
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
        modelOptions={modelOptions}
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
            : taskModelState.pending
        }
        modelContextTitle={
          modelSetup.title !== undefined
            ? modelSetup.title
            : newTaskDraftActive &&
                newTaskRequestedModel !== null &&
                !newTaskModelState.valid
              ? t("settings.new_task_model_invalid")
              : activeTask?.modelIntent?.state === "outcome_unknown"
                ? t("mutation.reason.persistence_outcome_unknown")
                : newTaskDraftActive
                  ? undefined
                  : t(
                      taskModelState.selectable && modelOptions.length === 0
                        ? "settings.task_model_catalog_unavailable"
                        : taskModelSelectionMessageId(
                            activeTask?.modelSelectionAvailability,
                          ),
                    )
        }
        modelNotice={modelNotice}
        actionDisabled={appMutationDisabled || workspaceChoosing}
        stopAction={stop.action}
        stopDisabled={stop.disabled}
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
        onRemoveAttachment={(token) => void removeAttachment(token)}
        loadAttachmentThumbnail={loadAttachmentThumbnail}
        securityEpoch={snapshot.securityEpoch}
        onOpenAttachment={onOpenAttachment}
        onSubmit={submit}
        onStop={stop.onStop}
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
              if (!handoff.rememberModel(option.modelRef)) return;
              setNewTaskRequestedModel(option.modelRef);
            }
            return;
          }
          void selectModelForTask(id);
        }}
        reasoningEffortPending={reasoningEffort.pending}
        onSelectReasoningEffort={(effort) =>
          void reasoningEffort.select(composerModelOption, effort)
        }
      />
    </>
  );
}
