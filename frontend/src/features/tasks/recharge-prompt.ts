import type { RunView, TaskView } from "../../contracts/contracts.ts";

/** What the balance prompt reads of the Task in view. */
export type RechargePromptTask = Pick<TaskView, "currentRunId" | "runs">;

/**
 * The balance prompt of the conversation in view (scripts/recharge-prompt.test.mjs):
 * the end of the current Run it last took in, and the Run it asks about
 * until the person answers.
 *
 * It lives as long as one view of one Task: the conversation keys it by the
 * connection generation, the security and history epochs, the account and
 * the Task, so another Task, another account or a new connection begins a
 * new one, which asks about nothing that ended before it.
 */
export type RechargePrompt = {
  /** The current Run whose end was taken in last. */
  readonly settled: string | null;
  /** The Run the prompt asks about, until the person answers. */
  readonly asking: string | null;
};

/** The Task's current Run: the one the Host names, else its latest. */
function currentRun(task: RechargePromptTask): RunView | null {
  return (
    task.runs.find((run) => run.id === task.currentRunId) ??
    task.runs.at(-1) ??
    null
  );
}

/**
 * Whether a Run failed because the Metask balance is insufficient, as the
 * Host says it: the first-party reason `metask_insufficient_balance` with
 * the guidance `recharge`. Nothing else asks: never a category, a code or a
 * message of the model error.
 */
export function insufficientBalance(run: RunView): boolean {
  return (
    run.terminal?.outcome === "failed" &&
    run.terminal.feedback.reason === "metask_insufficient_balance" &&
    run.terminal.feedback.guidance === "recharge"
  );
}

/**
 * The prompt as the conversation comes into view. A current Run that has
 * already ended is history, whatever it ended with: loading it or coming
 * back to it never asks.
 */
export function beginRechargePrompt(task: RechargePromptTask): RechargePrompt {
  const run = currentRun(task);
  return { settled: run?.terminal ? run.id : null, asking: null };
}

/**
 * Takes in the Task as the view shows it now. The current Run ending in
 * view is a live end, and so is a Run that became current after the view
 * began and shows already ended: the snapshots the view reads may skip the
 * moment it was in flight. A live end asks once, when the balance was
 * insufficient and nothing covered the conversation; an end taken in under
 * a cover asks nothing, then or later. Taking in the same end again, a
 * repeated synchronization, changes nothing.
 */
export function observeRechargePrompt(
  prompt: RechargePrompt,
  task: RechargePromptTask,
  covered: boolean,
): RechargePrompt {
  const run = currentRun(task);
  if (!run?.terminal || run.id === prompt.settled) return prompt;
  return {
    settled: run.id,
    asking: !covered && insufficientBalance(run) ? run.id : null,
  };
}

/**
 * Whether the prompt shows: the Run it asks about is still current, and
 * nothing covers the conversation. Under a cover it waits, unanswered.
 */
export function rechargePromptOpen(
  prompt: RechargePrompt,
  task: RechargePromptTask,
  covered: boolean,
): boolean {
  return (
    prompt.asking !== null && !covered && currentRun(task)?.id === prompt.asking
  );
}

/** The person answered: not now, closed, or top up. It never asks again. */
export function answerRechargePrompt(prompt: RechargePrompt): RechargePrompt {
  return prompt.asking === null ? prompt : { ...prompt, asking: null };
}
