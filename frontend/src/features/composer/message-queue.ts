import type {
  TaskView,
  WaitingInputQueue,
  WaitingInputView,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import { startingInput, turnUnderWay } from "../../stores/selectors.ts";
import { composerDraftUnsent, type ComposerDraft } from "./slash.ts";

/**
 * One message in a Task's queue, as the Host published it. The queue is the
 * Task's (docs/product-architecture.md §2.2): the Renderer only shows it and
 * sends commands that name a message by its operation id.
 */
export type QueuedMessage = WaitingInputView & { queue: WaitingInputQueue };

/** Whether a waiting message is one the user may still take back. */
export function isQueuedMessage(
  record: WaitingInputView,
): record is QueuedMessage {
  return Boolean(record.queue);
}

/**
 * The messages that wait behind something, in the order they will run. The
 * one nothing is ahead of reads in the conversation (`startingInput`).
 */
export function queuedMessages(
  task: TaskView | null | undefined,
): QueuedMessage[] {
  const starting = startingInput(task);
  return (task?.inputSubmissions ?? [])
    .filter((record) => record !== starting)
    .filter(isQueuedMessage);
}

/**
 * Where the messages this window is still sending read until the Host shows
 * them, which is where the Host's records of them will: in the queue behind
 * a turn or another message, and otherwise at the end of the
 * conversation, where the Run starts. A message the Host answered with
 * anything but acceptance stays in the conversation with its reason. `task`
 * is null while the Task itself is still to be made.
 */
export function placeLocalSubmissions<Entry extends { state: string }>(
  task: TaskView | null,
  entries: readonly Entry[],
): { visible: Entry[]; queued: Entry[] } {
  const visible: Entry[] = [];
  const queued: Entry[] = [];
  let ahead =
    task !== null &&
    (turnUnderWay(task) ||
      task.inputSubmissions.some((record) => record.state === "waiting"));
  for (const entry of entries) {
    const pending = entry.state === "submitting" || entry.state === "accepted";
    (pending && ahead ? queued : visible).push(entry);
    ahead ||= pending;
  }
  return { visible, queued };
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
