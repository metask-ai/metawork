import type {
  TaskView,
  WaitingInputQueue,
  WaitingInputView,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import { taskHasWork } from "../../stores/selectors.ts";
import { composerDraftUnsent, type ComposerDraft } from "./slash.ts";

/**
 * One message in a Task's queue, as the Host published it. The queue is the
 * Task's (docs/product-architecture.md §2.2): the Renderer only shows it and
 * sends commands that name a message by its operation id.
 */
export type QueuedMessage = WaitingInputView & { queue: WaitingInputQueue };

/** The Task's queued messages, in the order they will run. */
export function queuedMessages(
  task: TaskView | null | undefined,
): QueuedMessage[] {
  return (task?.inputSubmissions ?? []).filter(
    (record): record is QueuedMessage => Boolean(record.queue),
  );
}

/**
 * Where a message this window is still sending reads until the Host shows
 * it: in the queue when the Task already has work, since that is where the
 * Host will put it, and otherwise at the end of the conversation, where its
 * Run starts. A message the Host answered with anything but acceptance
 * stays in the conversation with its reason.
 */
export function localSubmissionQueued(
  task: TaskView | null | undefined,
  entry: { taskId: string | null; state: string },
) {
  return (
    task !== null &&
    task !== undefined &&
    entry.taskId === task.id &&
    (entry.state === "submitting" || entry.state === "accepted") &&
    taskHasWork(task)
  );
}

/** What a queue row shows of its message. */
export function queuedMessageSummary(message: QueuedMessage) {
  const input = message.input;
  switch (input.kind) {
    case "text":
      return {
        text: input.text,
        attachments: 0,
        quotes: input.quotes?.length ?? 0,
        skill: null,
      };
    case "skill":
      return {
        text: input.argumentValues.join(" "),
        attachments: 0,
        quotes: input.quotes?.length ?? 0,
        skill: input.displayName,
      };
    case "multimodal":
      return {
        text: input.text ?? "",
        attachments: input.attachments.length,
        quotes: input.quotes?.length ?? 0,
        skill: input.skill?.displayName ?? null,
      };
    // Named by the row itself: there is no message in it.
    case "retry":
      return { text: "", attachments: 0, quotes: 0, skill: null };
  }
}

/** What a queue row shows of a message this window is still sending. */
export function sendingSummary(draft: ComposerDraft) {
  return {
    text: draft.kind === "skill" ? draft.argumentValues.join(" ") : draft.text,
    attachments: draft.kind === "multimodal" ? draft.attachments.length : 0,
    quotes: draft.quotes.length,
  };
}

/** Why "insert now" is unavailable for this row, or null when it is. */
export function insertUnavailable(message: QueuedMessage): MessageId | null {
  if (message.queue.phase !== "queued") return null;
  const blocker = message.queue.insertBlocker;
  return blocker === null ? null : `queue.insert_blocker.${blocker}`;
}

/**
 * Why "stop and send" is unavailable for this row, or null when it is not.
 * What only keeps a message out of the Run in flight does not keep it from
 * going next in that Run's place. `historyUnconfirmed`: nobody can tell yet
 * whether the last change of the history was saved, and no message goes
 * before that.
 */
export function interruptUnavailable(
  message: QueuedMessage,
  historyUnconfirmed: boolean,
): MessageId | null {
  switch (message.queue.insertBlocker) {
    case null:
    case "unsupported_input":
    case "skill_run":
    case "capacity_reached":
      return historyUnconfirmed ? "queue.interrupt_history_unconfirmed" : null;
    default:
      return insertUnavailable(message);
  }
}

/** The first queued message in FIFO order that can be inserted now, if any. */
export function firstInsertableQueuedMessage(
  messages: readonly QueuedMessage[],
): QueuedMessage | null {
  return (
    messages.find(
      (message) =>
        message.queue.phase === "queued" && insertUnavailable(message) === null,
    ) ?? null
  );
}

/**
 * The draft editing this message leaves in the composer, or why it cannot
 * be taken back now. It is taken back only into an empty composer: what
 * the user is writing is never merged with it (#701).
 */
export function queuedMessageEdit(
  message: QueuedMessage,
  draft: ComposerDraft,
  draftOf: (message: QueuedMessage) => ComposerDraft | null,
): { draft: ComposerDraft } | { blocked: MessageId } {
  if (message.queue.phase === "starting")
    return { blocked: "queue.edit_blocked.starting" };
  const restored = draftOf(message);
  if (!restored) return { blocked: "queue.edit_blocked.redacted" };
  if (composerDraftUnsent(draft))
    return { blocked: "queue.edit_blocked.draft" };
  return { draft: restored };
}
