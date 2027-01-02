import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { goalWords, sentGoal } from "../../contracts/goal-command.ts";
import { useI18n } from "../../i18n/context.ts";
import {
  firstInsertableQueuedMessage,
  insertUnavailable,
  interruptUnavailable,
  queuedMessageEdit,
  queuedMessageSummary,
  sendingSummary,
  type QueuedMessage,
} from "./message-queue.ts";
import {
  composerInsertsQueued,
  draftSkillSelection,
  type ComposerDraft,
} from "./slash.ts";

export type QueueAction = "insert" | "interrupt" | "edit" | "remove";

/**
 * Taking a message back before its Run begins: into the composer, or for
 * good. A retry holds no message to edit.
 */
export function TakeBackActions({
  message,
  draft,
  draftOf,
  onAction,
}: {
  message: QueuedMessage;
  /** The draft an edit would go into. */
  draft: ComposerDraft;
  draftOf: (message: QueuedMessage) => ComposerDraft | null;
  onAction: (action: "edit" | "remove") => void;
}) {
  const { t } = useI18n();
  const edit = queuedMessageEdit(message, draft, draftOf);
  const editBlocked = "blocked" in edit ? edit.blocked : null;
  return (
    <>
      {message.input.kind !== "retry" && (
        <Button
          type="button"
          variant="ghost"
          size="icon"
          aria-label={t("queue.edit")}
          title={t(editBlocked ?? "queue.edit")}
          disabled={editBlocked !== null}
          onClick={() => onAction("edit")}
        >
          <Icon name="edit" />
        </Button>
      )}
      <Button
        type="button"
        variant="ghost"
        size="icon"
        aria-label={t("queue.remove")}
        title={t("queue.remove")}
        disabled={message.queue.phase === "starting"}
        onClick={() => onAction("remove")}
      >
        <Icon name="trash" />
      </Button>
    </>
  );
}

/**
 * The Task's queue, right above the composer: the messages that wait behind
 * something for a Run of their own, in the order they will run. The list is
 * the state; it has no heading of its own.
 */
export function MessageQueue({
  messages,
  sending = [],
  draft,
  draftOf,
  shortcutEnabled = false,
  historyUnconfirmed = false,
  onAction,
}: {
  messages: readonly QueuedMessage[];
  /** Messages this window is still sending to a Task that has work: they
   * join the queue when the Host answers, so they read here meanwhile. */
  sending?: readonly { operationId: string; draft: ComposerDraft }[];
  draft: ComposerDraft;
  draftOf: (message: QueuedMessage) => ComposerDraft | null;
  /** Whether empty-draft Ctrl+Enter / macOS Cmd+Enter can insert right now. */
  shortcutEnabled?: boolean;
  /** Nobody can tell yet whether the last change of the history was saved, and
   * no message goes before that, so no Run is stopped for one either. */
  historyUnconfirmed?: boolean;
  onAction: (message: QueuedMessage, action: QueueAction) => void;
}) {
  const { t } = useI18n();
  if (messages.length === 0 && sending.length === 0) return null;
  const firstInsertableId =
    shortcutEnabled && composerInsertsQueued(draft)
      ? (firstInsertableQueuedMessage(messages)?.submission.operationId ?? null)
      : null;
  return (
    <ol className="composer-queue" aria-label={t("queue.label")}>
      {messages.map((message) => {
        const summary = queuedMessageSummary(message);
        const phase = message.queue.phase;
        const insertBlocked = insertUnavailable(message);
        const interruptBlocked = interruptUnavailable(
          message,
          historyUnconfirmed,
        );
        const isInsertShortcutTarget =
          message.submission.operationId === firstInsertableId;
        // A retry holds no message to insert or edit; it only waits here
        // until its Run starts, and can be removed meanwhile.
        const retry = message.input.kind === "retry";
        const goal = summary.skill === null ? sentGoal(summary.text) : null;
        return (
          <li
            key={message.submission.operationId}
            className="composer-queue-item"
            data-phase={phase}
          >
            <div className="composer-queue-copy">
              {(retry || summary.text) && (
                <p className="composer-queue-text">
                  {retry ? t("run.retry") : (goal ?? summary.text)}
                </p>
              )}
              {(goal !== null ||
                summary.skill !== null ||
                summary.quotes > 0 ||
                summary.attachments > 0) && (
                <p className="composer-queue-tags">
                  {goal !== null && (
                    <span className="composer-queue-tag">
                      {t("goal.label")}
                    </span>
                  )}
                  {summary.skill !== null && (
                    <span className="composer-queue-tag">{summary.skill}</span>
                  )}
                  {summary.quotes > 0 && (
                    <span className="composer-queue-tag">
                      {t("queue.quotes", { count: summary.quotes })}
                    </span>
                  )}
                  {summary.attachments > 0 && (
                    <span className="composer-queue-tag">
                      {t("queue.attachments", { count: summary.attachments })}
                    </span>
                  )}
                </p>
              )}
              {message.queue.insertNotice && (
                <p className="composer-queue-notice">
                  {t(`queue.notice.${message.queue.insertNotice}`)}
                </p>
              )}
            </div>
            <div className="composer-queue-actions">
              {phase === "queued" ? (
                retry ? null : (
                  <>
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon"
                      aria-label={t("queue.insert_now")}
                      title={
                        insertBlocked
                          ? t(insertBlocked)
                          : isInsertShortcutTarget
                            ? t("queue.insert_now_shortcut", {
                                shortcut: "Ctrl+Enter",
                              })
                            : t("queue.insert_now")
                      }
                      disabled={insertBlocked !== null}
                      onClick={() => onAction(message, "insert")}
                    >
                      <Icon name="send" />
                    </Button>
                    <Button
                      type="button"
                      variant="ghost"
                      size="icon"
                      aria-label={t("queue.interrupt")}
                      title={t(interruptBlocked ?? "queue.interrupt")}
                      disabled={interruptBlocked !== null}
                      onClick={() => onAction(message, "interrupt")}
                    >
                      <Icon name="stop-and-send" />
                    </Button>
                  </>
                )
              ) : (
                <span className="composer-queue-status" role="status">
                  {t("queue.inserting")}
                </span>
              )}
              <TakeBackActions
                message={message}
                draft={draft}
                draftOf={draftOf}
                onAction={(action) => onAction(message, action)}
              />
            </div>
          </li>
        );
      })}
      {sending.map(({ operationId, draft: sent }) => {
        const summary = sendingSummary(sent);
        const goal =
          draftSkillSelection(sent) === null ? goalWords(summary.text) : null;
        return (
          <li
            key={operationId}
            className="composer-queue-item"
            data-phase="sending"
          >
            <div className="composer-queue-copy">
              {summary.text && (
                <p className="composer-queue-text">{goal ?? summary.text}</p>
              )}
              {(goal !== null ||
                summary.quotes > 0 ||
                summary.attachments > 0) && (
                <p className="composer-queue-tags">
                  {goal !== null && (
                    <span className="composer-queue-tag">
                      {t("goal.label")}
                    </span>
                  )}
                  {summary.quotes > 0 && (
                    <span className="composer-queue-tag">
                      {t("queue.quotes", { count: summary.quotes })}
                    </span>
                  )}
                  {summary.attachments > 0 && (
                    <span className="composer-queue-tag">
                      {t("queue.attachments", { count: summary.attachments })}
                    </span>
                  )}
                </p>
              )}
            </div>
            <span className="composer-queue-status" role="status">
              {t("queue.sending")}
            </span>
          </li>
        );
      })}
    </ol>
  );
}
