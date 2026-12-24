import type { TaskView, WaitingInputView } from "../../contracts/contracts.ts";
import type { ComposerDraft } from "./slash.ts";

/**
 * Messages the Host did not send because the conversation had gone on
 * elsewhere, oldest first. They belong back in the input: the user reads
 * what is new and sends again.
 */
export function returnedMessages(task: TaskView | null): WaitingInputView[] {
  return (task?.inputSubmissions ?? []).filter(
    (record) =>
      record.state === "failed" && record.reason === "conversation_moved_on",
  );
}

/**
 * The draft with those messages before what was typed since, and which of
 * them it holds; null when it can hold none. Not a character of either is
 * dropped: a message whose text is not all here (it was redacted, or it had
 * files or a Skill) stays in the conversation, where it can be sent again.
 *
 * A text the draft begins with already came back once, and the Host has not
 * let go of its copy: it is not put in twice.
 */
export function draftWithReturned(
  returned: readonly WaitingInputView[],
  draft: ComposerDraft,
): { draft: ComposerDraft; operationIds: string[] } | null {
  // A Skill's draft holds arguments, not a text to write before.
  if (draft.kind === "skill") return null;
  const texts: string[] = [];
  const operationIds: string[] = [];
  for (const { input, submission } of returned) {
    if (input.kind !== "text" || input.redacted) continue;
    texts.push(input.text);
    operationIds.push(submission.operationId);
  }
  if (operationIds.length === 0) return null;
  const before = texts.join("\n\n");
  if (draft.text === before || draft.text.startsWith(`${before}\n\n`))
    return { draft, operationIds };
  return {
    draft: {
      ...draft,
      text: draft.text === "" ? before : `${before}\n\n${draft.text}`,
    },
    operationIds,
  };
}
