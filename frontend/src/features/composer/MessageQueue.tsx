import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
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
import { composerInsertsQueued, type ComposerDraft } from "./slash.ts";

export type QueueAction = "insert" | "interrupt" | "edit" | "remove";

/**
 * The Task's queue, right above the composer: the messages that wait for a
 * Run of their own, in the order they will run. The list is the state; it
 * has no heading of its own.
 */
export function MessageQueue({
  messages,
  sending = [],
  draft,
  draftOf,
  shortcutEnabled = false,
  historyUnconfirmed = false,
  runInFlight = false,
  onAction,
}: {
  messages: readonly QueuedMessage[];
  /** Messages this window is still sending to a Task that has work: they
   * join the queue when the Host answers, so they read here meanwhile. */
  sending?: readonly { operationId: string; draft: ComposerDraft }[];
  /** The draft an edit would go into. */
  draft: ComposerDraft;
  draftOf: (message: QueuedMessage) => ComposerDraft | null;
  /** Whether empty-draft Ctrl+Enter / macOS Cmd+Enter can insert right now. */
  shortcutEnabled?: boolean;
  /** Nobody can tell yet whether the last change of the history was saved, and
   * no message goes before that. The first of them says so where it is all they
   * wait for. */
  historyUnconfirmed?: boolean;
  runInFlight?: boolean;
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
      {messages.map((message, index) => {
        const summary = queuedMessageSummary(message);
        const phase = message.queue.phase;
        const insertBlocked = insertUnavailable(message);
        const interruptBlocked = interruptUnavailable(
          message,
          historyUnconfirmed,
        );
        const isInsertShortcutTarget =
          message.submission.operationId === firstInsertableId;
        const edit = queuedMessageEdit(message, draft, draftOf);
        const editBlocked = "blocked" in edit ? edit.blocked : null;
        // A retry holds no message to insert or edit; it only waits here
        // until its Run starts, and can be removed meanwhile.
        const retry = message.input.kind === "retry";
        return (
          <li
            key={message.submission.operationId}
            className="composer-queue-item"
            data-phase={phase}
          >
            <div className="composer-queue-copy">
              {(retry || summary.text) && (
                <p className="composer-queue-text">
                  {retry ? t("run.retry") : summary.text}
                </p>
              )}
              {(summary.skill !== null ||
                summary.quotes > 0 ||
                summary.attachments > 0) && (
                <p className="composer-queue-tags">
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
              {historyUnconfirmed &&
                !runInFlight &&
                index === 0 &&
                phase === "queued" && (
                  <p className="composer-queue-notice" role="status">
                    {t("input.waiting_for_history")}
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
                  {t(
                    phase === "inserting"
                      ? "queue.inserting"
                      : "queue.starting",
                  )}
                </span>
              )}
              {!retry && (
                <Button
                  type="button"
                  variant="ghost"
                  size="icon"
                  aria-label={t("queue.edit")}
                  title={t(editBlocked ?? "queue.edit")}
                  disabled={editBlocked !== null}
                  onClick={() => onAction(message, "edit")}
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
                disabled={phase === "starting"}
                onClick={() => onAction(message, "remove")}
              >
                <Icon name="trash" />
              </Button>
            </div>
          </li>
        );
      })}
      {sending.map(({ operationId, draft: sent }) => {
        const summary = sendingSummary(sent);
        return (
          <li
            key={operationId}
            className="composer-queue-item"
            data-phase="sending"
          >
            <div className="composer-queue-copy">
              {summary.text && (
                <p className="composer-queue-text">{summary.text}</p>
              )}
              {(summary.quotes > 0 || summary.attachments > 0) && (
                <p className="composer-queue-tags">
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
