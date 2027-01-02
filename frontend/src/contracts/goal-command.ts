/** The most characters the Host takes for a goal (`task_state.Goal`). */
export const maxGoalCharacters = 4000;

export type GoalCommand =
  /** Sent as `text`, the one form the Host reads a goal from. */
  | { kind: "set"; text: string }
  | { kind: "end" }
  | { kind: "resume" }
  | { kind: "empty" }
  | { kind: "too_long" }
  /** A MetaCodes command MetaWork has nothing for. */
  | { kind: "unsupported" };

export type GoalNote =
  | "empty"
  | "too_long"
  | "unsupported"
  /** There is no goal to end or go on with. */
  | "none"
  /** Why the goal cannot go on: it does, the Task is at work, it waits for
   * an answer, or its last turn is to be taken up from its own card first. */
  | "active"
  | "busy"
  | "waiting"
  | "unfinished"
  | "failed";

/** What a message that is edited is told where `/goal` sets no goal. */
export function goalNoteMessageId(
  kind: Exclude<GoalCommand["kind"], "set">,
): `goal.note.${GoalNote}` {
  return kind === "empty" || kind === "too_long"
    ? `goal.note.${kind}`
    : "goal.note.unsupported";
}

const elsewhere =
  /^(?:view|status|help|pause|block|blocked|edit(?:\s[\s\S]*)?|budget(?:\s+(?:[\d.,_]+[km]?|none|off|clear))?|run\s+\d+)$/i;

/**
 * What a draft that begins with `/goal` asks for; null for any other. The
 * only place the command is read. A word that is also a MetaCodes command
 * counts as one only when it is all there is: `/goal stop` ends the goal, and
 * `/goal stop the leak` sets one.
 */
export function parseGoalCommand(text: string): GoalCommand | null {
  const match = text.match(/^\s*\/goal(?:\s+([\s\S]*))?$/i);
  if (!match) return null;
  const said = (match[1] ?? "").trim();
  if (/^(?:stop|clear|complete)$/i.test(said)) return { kind: "end" };
  if (/^(?:run|resume)$/i.test(said)) return { kind: "resume" };
  if (elsewhere.test(said)) return { kind: "unsupported" };
  const objective = said.replace(/^set(?:\s+|$)/i, "");
  if (objective === "") return { kind: "empty" };
  if ([...objective].length > maxGoalCharacters) return { kind: "too_long" };
  return { kind: "set", text: `/goal ${objective}` };
}
