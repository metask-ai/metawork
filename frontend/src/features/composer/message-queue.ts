import type {
  TaskView,
  WaitingInputQueue,
  WaitingInputView,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import { pendingInputContinuation } from "../../stores/selectors.ts";
import { taskHasSubmission } from "./submitTaskInstruction.ts";
import {
  composerDraftHasContent,
  composerDraftWithinLimits,
  type ComposerDraft,
} from "./slash.ts";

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
 * Whether the Task has work in hand: an operation, a continuation or a
 * waiting message. A message sent now waits in its queue.
 */
export function taskHasWork(task: TaskView | null | undefined) {
  return Boolean(
    task?.activeOperation ||
    pendingInputContinuation(task ?? null) ||
    task?.inputSubmissions.some((record) => record.state === "waiting"),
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
      return { text: input.text, attachments: 0, skill: null };
    case "skill":
      return {
        text: input.argumentValues.join(" "),
        attachments: 0,
        skill: input.displayName,
      };
    case "multimodal":
      return {
        text: input.text ?? "",
        attachments: input.attachments.length,
        skill: input.skill?.displayName ?? null,
      };
  }
}

/** What a queue row shows of a message this window is still sending. */
export function sendingSummary(draft: ComposerDraft) {
  return draft.kind === "skill"
    ? { text: draft.argumentValues.join(" "), attachments: 0 }
    : {
        text: draft.text,
        attachments: draft.kind === "multimodal" ? draft.attachments.length : 0,
      };
}

/** Why "insert now" is unavailable for this row, or null when it is. */
export function insertUnavailable(message: QueuedMessage): MessageId | null {
  if (message.queue.phase !== "queued") return null;
  const blocker = message.queue.insertBlocker;
  return blocker === null ? null : `queue.insert_blocker.${blocker}`;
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
 * be taken back now. The message goes back above what the user is writing;
 * a Skill or attachment draft is the user's own composition and is never
 * merged into.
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
  if (!composerDraftHasContent(draft)) return { draft: restored };
  if (draft.kind !== "text" || restored.kind !== "text")
    return { blocked: "queue.edit_blocked.draft" };
  const merged: ComposerDraft = {
    ...restored,
    text: [restored.text, draft.text].join("\n\n"),
  };
  return composerDraftWithinLimits(merged)
    ? { draft: merged }
    : { blocked: "queue.edit_blocked.draft" };
}

/**
 * Which queued messages Stop takes back into the draft, as the Task
 * shows them now. All of them when all of them fit there as text, so
 * nothing the user wrote is dropped on the way; otherwise none, and they
 * stay in the conversation as stopped, where the input history still
 * recalls them. The Host takes back only the messages named here: one it
 * accepted after this reading stays in the record as stopped too.
 */
export function queuedStopPlan(
  task: TaskView | null | undefined,
  draft: ComposerDraft,
): { returnToDraft: string[]; messages: QueuedMessage[] } {
  const none = { returnToDraft: [], messages: [] };
  const messages = queuedMessages(task);
  if (messages.length === 0 || draft.kind !== "text") return none;
  const texts: string[] = [];
  for (const message of messages) {
    if (message.input.kind !== "text" || message.input.redacted) return none;
    texts.push(message.input.text);
  }
  const merged = [...texts, draft.text].filter(
    (part) => part.trim().length !== 0,
  );
  return composerDraftWithinLimits({ kind: "text", text: merged.join("\n\n") })
    ? {
        returnToDraft: messages.map(
          (message) => message.submission.operationId,
        ),
        messages,
      }
    : none;
}

/**
 * The text of the queued messages a Stop took out of the Task, read from
 * what the Host published afterwards: a message that is nowhere in the Task
 * any more went back to the draft. Reading the result rather than the
 * acknowledgement means an answer lost on the way loses no text either.
 */
export function returnedQueuedTexts(
  messages: readonly QueuedMessage[],
  task: TaskView | undefined,
): string[] {
  if (!task) return [];
  return messages.flatMap((message) =>
    message.input.kind === "text" &&
    !taskHasSubmission(task, message.submission.operationId)
      ? [message.input.text]
      : [],
  );
}
