import type { ComponentProps, RefObject } from "react";
import type { ConnectorNames } from "../../components/connector-tool-name.ts";
import type { AppSnapshot, TaskView } from "../../contracts/contracts.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useNavigationActions } from "../../stores/react/navigation.ts";
import { BalanceRechargePrompt } from "./BalanceRechargePrompt.tsx";
import { useSharedText } from "./hooks/shared-text.ts";
import { useTurnStartAnswer } from "./hooks/turn-start.ts";
import type { TaskRun } from "./hooks/task-run.ts";
import { StartedFrom } from "./SeparateTasks.tsx";
import { SharedMessages } from "./SharedMessages.tsx";
import { ExecutionRefused } from "./ExecutionRefused.tsx";
import { SharedTaskBanner } from "./SharedTaskBanner.tsx";
import { sharedMessagesHeading, sharedSegmentShown } from "./shared-task.ts";
import { TaskContent } from "./TaskContent.tsx";

type ContentProps = ComponentProps<typeof TaskContent>;

/**
 * The shown Task's conversation: TaskContent over the Run's own state and
 * commands (`useTaskRun`), and what other features give it through the App
 * — the Composer's local messages and retry, the Task panel's entries, the
 * approvals' answer, the feedback reports, the recharge and the cards under
 * a Run.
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
  connectorNames,
  covered,
  composer,
  ...given
}: {
  run: TaskRun;
  task: TaskView | null;
  /** The snapshot the App renders. */
  snapshot: AppSnapshot;
  activeTaskId: string | null;
  connectorNames: ConnectorNames;
  /** Whether the App holds something over the conversation. */
  covered: boolean;
  /** The Composer: focus returns there when the balance prompt closes. */
  composer: RefObject<HTMLElement | null>;
} & Pick<
  ContentProps,
  | "snapshotReceivedAt"
  | "localSubmissions"
  | "requestingStop"
  | "onInspectDraft"
  | "onShowOutputs"
  | "onReviewFileChanges"
  | "onPreviewWorkspaceFile"
  | "workspaceRoot"
  | "workspaceIdentity"
  | "onRespond"
  | "renderPendingUi"
  | "renderWaitingActions"
  | "onReport"
  | "onRunError"
  | "metaskPages"
  | "renderRunSupplement"
  | "webLink"
  | "onOpenSentAttachment"
  | "quotesAvailable"
  | "onAddQuotes"
  | "onCancelTurnStart"
>) {
  const { generation, unavailable } = useHostSession();
  const answerTurnStart = useTurnStartAnswer();
  const navigation = useNavigationActions();
  const metaskPages = given.metaskPages;
  const shared = useSharedText(task ?? undefined, snapshot.securityEpoch);
  const writtenElsewhere: NonNullable<
    ContentProps["writtenElsewhere"]
  >[number][] = [];
  const segments = task?.sharedSegments;
  segments?.items.forEach((segment, index) => {
    const shown = sharedSegmentShown(
      segments,
      index,
      shared.adopted,
      shared.arrived,
    );
    if (shown)
      writtenElsewhere.push({
        key: `shared:${segment.first}`,
        afterRunId: segment.afterRunId,
        content: (
          <SharedMessages
            label={shown.heading}
            note={shown.note}
            messages={shown.messages}
            webLink={given.webLink}
          />
        ),
      });
  });
  if (shared.latest && shared.latest.text.messages.length > 0) {
    const { text, content } = shared.latest;
    const label = sharedMessagesHeading[content.writer];
    writtenElsewhere.push({
      key: "shared:latest",
      afterRunId: content.afterRunId,
      content: (
        <SharedMessages
          label={label}
          heading={content.rewritten ? "shared.messages.rewritten" : label}
          note={
            text.first > content.begins ? "shared.messages.earlier" : undefined
          }
          messages={text.messages}
          webLink={given.webLink}
        />
      ),
    });
  }
  const summary = snapshot.taskIndex.find((entry) => entry.id === task?.id);
  return (
    <>
      <StartedFrom task={summary} tasks={snapshot.taskIndex} />
      <SharedTaskBanner
        task={task}
        summary={summary}
        folder={snapshot.sharedFolder}
      />
      {task && (
        <ExecutionRefused
          execution={snapshot.execution}
          disabled={unavailable}
          onRestart={() => run.restartExecution(task.id)}
        />
      )}
      <TaskContent
        onReport={given.onReport}
        onRunError={given.onRunError}
        key={`${generation}:${snapshot.securityEpoch}:${snapshot.historyEpoch}`}
        task={task}
        turnStart={
          snapshot.taskPage?.task.id === activeTaskId
            ? snapshot.taskPage.turnStart
            : null
        }
        onAnswerTurnStart={async (operationId, revision, answer) => {
          if (!task) return false;
          return answerTurnStart(task.id, operationId, revision, answer);
        }}
        onCancelTurnStart={given.onCancelTurnStart}
        writtenElsewhere={writtenElsewhere}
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
        responseDisabled={unavailable}
        execution={snapshot.execution}
        historyUnconfirmed={
          snapshot.capabilities.taskHistoryPersistenceHealth ===
          "outcome_unknown"
        }
        fileChangesEnabled={snapshot.capabilities.typedFileChanges}
        outputsEnabled={snapshot.capabilities.typedOutputs}
        onShowOutputs={given.onShowOutputs}
        onCompact={run.compact}
        onInspectDraft={given.onInspectDraft}
        onRetryRun={run.retryRun}
        onContinueRun={run.continueRun}
        onRestartExecution={run.restartExecution}
        onRetryInput={run.retryInput}
        onDiscardInputRetry={run.discardInputRetry}
        onDeleteInput={run.deleteInput}
        onEditInput={run.editInput}
        quotesAvailable={given.quotesAvailable}
        onAddQuotes={given.onAddQuotes}
        onOpenSettings={navigation.openSettings}
        onOpenConnectors={() => navigation.openAppPage("mcp")}
        connectorNames={connectorNames}
        metaskPages={given.metaskPages}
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
        renderWaitingActions={given.renderWaitingActions}
      />
      {task && metaskPages?.available && !unavailable && (
        <BalanceRechargePrompt
          key={`${generation}:${snapshot.securityEpoch}:${snapshot.historyEpoch}:${snapshot.account.accountId}:${task.id}`}
          task={task}
          covered={covered}
          busy={metaskPages.busy}
          returnFocus={composer}
          onOpenRecharge={(runId) => metaskPages.onOpen("recharge", runId)}
        />
      )}
    </>
  );
}
