import type {
  RunView,
  TaskView,
  TurnStartView,
  WaitingInputView,
} from "../../contracts/contracts.ts";
import {
  maxMessageQuotes,
  type MessageQuote,
} from "../../contracts/message-quotes.ts";
import type { ComposerDraft } from "./slash.ts";

type Returned = {
  submission: { operationId: string };
  input: RunView["input"];
  refusedInput?: RunView["refusedInput"];
  reason?: WaitingInputView["reason"];
  missingReference?: boolean;
};

/**
 * Messages that belong back in the input, oldest first: those the Host did not
 * send because the conversation had gone on elsewhere, which the user sends
 * again after reading what is new, edits that can no longer replace their
 * message, those whose model was not taken, which the user sends again with one
 * or the other, and those the model has no room for, which the user shortens.
 */
export function returnedMessages(
  task: TaskView | null,
  turnStart?: TurnStartView | null,
): Returned[] {
  const refused = (task?.runs ?? []).flatMap((run) =>
    run.refusedInput?.returned && run.submission !== null
      ? [
          {
            submission: run.submission,
            input: run.input,
            refusedInput: run.refusedInput,
          },
        ]
      : [],
  );
  const moved: WaitingInputView[] = (task?.inputSubmissions ?? []).filter(
    (record) =>
      record.state === "failed" &&
      (record.reason === "conversation_moved_on" ||
        record.reason === "edit_continued_elsewhere" ||
        record.reason === "model_not_changed" ||
        record.reason === "edit_model_not_changed"),
  );
  const missingReference =
    turnStart?.state === "returned"
      ? (task?.inputSubmissions ?? [])
          .filter(
            (record) =>
              record.submission.operationId === turnStart.operationId &&
              record.state === "cancelled",
          )
          .map((record) =>
            record.input.kind === "multimodal"
              ? { ...record, missingReference: true }
              : record,
          )
      : [];
  return [...refused, ...moved, ...missingReference];
}

/**
 * The draft with those messages before what was typed since, and which of
 * them it holds; null when it can hold none. Not a character of either is
 * dropped: a message whose text is not all here (it was redacted, or it had
 * files or a Skill), or with more quotes than one message may have here, stays
 * in the conversation, where it can be sent again. What a message quotes comes
 * back with it. One the model has no room for cannot be sent again: its text
 * comes back first, and the draft says that its files are to be chosen again
 * until they are back too.
 *
 * A text the draft begins with already came back once, and the Host has not
 * let go of its copy: it is not put in twice.
 */
export function draftWithReturned(
  returned: readonly Returned[],
  draft: ComposerDraft,
): { draft: ComposerDraft; operationIds: string[] } | null {
  // A Skill's draft holds arguments, not a text to write before.
  if (draft.kind === "skill") return null;
  const texts: string[] = [];
  let quotes: MessageQuote[] = [];
  let typed = draft.quotes;
  const operationIds: string[] = [];
  let filesLeft = false;
  for (const {
    input,
    submission,
    refusedInput,
    missingReference,
  } of returned) {
    const withFiles =
      (refusedInput !== undefined || missingReference) &&
      input.kind === "multimodal" &&
      input.skill === null;
    if ((input.kind !== "text" && !withFiles) || input.redacted) continue;
    const back = [...quotes, ...(input.quotes ?? [])];
    const others = draft.quotes.filter(
      (own) =>
        !back.some(
          ({ source, text }) => source === own.source && text === own.text,
        ),
    );
    if (back.length + others.length > maxMessageQuotes) continue;
    quotes = back;
    typed = others;
    if (input.text) texts.push(input.text);
    if (withFiles && input.attachments.length > 0) filesLeft = true;
    operationIds.push(submission.operationId);
  }
  if (operationIds.length === 0) return null;
  const before = texts.join("\n\n");
  const isBack =
    before === "" ||
    draft.text === before ||
    draft.text.startsWith(`${before}\n\n`);
  const text = draft.text === "" ? before : `${before}\n\n${draft.text}`;
  const marked: ComposerDraft =
    filesLeft && draft.kind === "text"
      ? { ...draft, attachmentsReloadRequired: true }
      : draft;
  return {
    draft: {
      ...marked,
      text: isBack ? draft.text : text,
      quotes: [...quotes, ...typed],
    },
    operationIds,
  };
}
