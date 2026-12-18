import type { ComponentProps, RefObject } from "react";
import type { AppSnapshot, TaskView } from "../../contracts/contracts.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useNavigationActions } from "../../stores/react/navigation.ts";
import { BalanceRechargePrompt } from "./BalanceRechargePrompt.tsx";
import type { TaskRun } from "./hooks/task-run.ts";
import { TaskContent } from "./TaskContent.tsx";

type ContentProps = ComponentProps<typeof TaskContent>;

/**
 * The shown Task's conversation: TaskContent over the Run's own state and
 * commands (`useTaskRun`), and what other features give it through the App
 * — the Composer's local messages and retry, the Task panel's entries, the
 * approvals' answer, the feedback reports, the recharge and the cards under
 * a Run (plan §10.19).
 *
 * It also asks once to top up when the current Run fails in view for the
 * Metask balance (BalanceRechargePrompt), with the recharge the Run's card
 * offers; the App says whether anything is over the conversation.
 */
export function TaskConversation({
  run,
  task,
  snapshot,
  activeTaskId,
  covered,
  composer,
  ...given
}: {
  run: TaskRun;
  task: TaskView | null;
  /** The snapshot the App renders. */
  snapshot: AppSnapshot;
  activeTaskId: string | null;
  /** Whether the App holds something over the conversation. */
  covered: boolean;
  /** The Composer: focus returns there when the balance prompt closes. */
  composer: RefObject<HTMLElement | null>;
} & Pick<
  ContentProps,
  | "snapshotReceivedAt"
  | "localSubmissions"
  | "requestingStop"
  | "composerHasDraft"
  | "retryAvailable"
  | "onPrepareRetry"
  | "onInspectDraft"
  | "onShowOutputs"
  | "onPreviewFile"
  | "onReviewFileChanges"
  | "onPreviewWorkspaceFile"
  | "workspaceRoot"
  | "workspaceIdentity"
  | "onRespond"
  | "renderPendingUi"
  | "onReport"
  | "onRunError"
  | "recharge"
  | "renderRunSupplement"
  | "webLink"
  | "onOpenSentAttachment"
>) {
  const { generation, unavailable } = useHostSession();
  const navigation = useNavigationActions();
  const connectorName = (namespace: string) =>
    snapshot.mcp?.servers.find((server) => server.namespace === namespace)
      ?.displayName ?? null;
  const recharge = given.recharge;
  return (
    <>
      <TaskContent
        onReport={given.onReport}
        onRunError={given.onRunError}
        key={`${generation}:${snapshot.securityEpoch}:${snapshot.historyEpoch}`}
        task={task}
        renderRunSupplement={given.renderRunSupplement}
        memory={run.memory}
        history={run.history.content}
        runManifest={
          snapshot.taskPage?.task.id === activeTaskId
            ? snapshot.taskPage.runManifest
            : undefined
        }
        localSubmissions={given.localSubmissions}
        webLink={given.webLink}
        snapshotReceivedAt={given.snapshotReceivedAt}
        synchronized={!unavailable}
        requestingStop={given.requestingStop}
        revision={snapshot.revision}
        composerHasDraft={given.composerHasDraft}
        retryAvailable={given.retryAvailable}
        responseDisabled={unavailable}
        fileChangesEnabled={snapshot.capabilities.typedFileChanges}
        outputsEnabled={snapshot.capabilities.typedOutputs}
        onShowOutputs={given.onShowOutputs}
        onCompact={run.compact}
        onInspectDraft={given.onInspectDraft}
        onPrepareRetry={given.onPrepareRetry}
        onRetryInput={run.retryInput}
        onDiscardInputRetry={run.discardInputRetry}
        onEditInput={run.editInput}
        onOpenSettings={navigation.openSettings}
        onOpenConnectors={() => navigation.openAppPage("mcp")}
        connectorName={connectorName}
        recharge={given.recharge}
        onPreviewFile={given.onPreviewFile}
        loadRunTools={run.loadRunTools}
        securityEpoch={snapshot.securityEpoch}
        workspaceRoot={given.workspaceRoot}
        workspaceIdentity={given.workspaceIdentity}
        onPreviewWorkspaceFile={given.onPreviewWorkspaceFile}
        loadFilePreview={run.loadFilePreview}
        loadFileThumbnail={run.loadFileThumbnail}
        describeFile={run.describeFile}
        loadAttachmentThumbnail={run.loadAttachmentThumbnail}
        onOpenSentAttachment={given.onOpenSentAttachment}
        onReviewFileChanges={given.onReviewFileChanges}
        onRespond={given.onRespond}
        renderPendingUi={given.renderPendingUi}
      />
      {task && recharge?.available && !unavailable && (
        <BalanceRechargePrompt
          key={`${generation}:${snapshot.securityEpoch}:${snapshot.historyEpoch}:${snapshot.account.accountId}:${task.id}`}
          task={task}
          covered={covered}
          busy={recharge.busy}
          returnFocus={composer}
          onOpenRecharge={recharge.onOpen}
        />
      )}
    </>
  );
}
