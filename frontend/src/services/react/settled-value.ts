import type { HostCommandOutcome } from "./host-command.ts";

/**
 * What a view awaiting a Host command is rejected with when the command's
 * result arrives in a newer generation (plan §5.3, `stale`). It is not a
 * failure: the view shows nothing for it and returns, and its `finally`
 * still runs, so what it holds in flight ends. Tell it apart as AbortError
 * is told apart, with `isStaleHostCommand`.
 */
export class StaleHostCommandError extends Error {
  constructor() {
    super("The Host command's result belongs to an older generation");
    this.name = "StaleHostCommandError";
  }
}

/** Whether `error` is a command result an older generation owned. */
export function isStaleHostCommand(
  error: unknown,
): error is StaleHostCommandError {
  return error instanceof StaleHostCommandError;
}

/**
 * A useHostCommand outcome as a view that awaits its command takes it: the
 * command's value, or its error thrown. A command the session could not
 * take was not sent, and fails. A result of an older generation rejects
 * with StaleHostCommandError, so nothing after the view's await runs, a
 * Task a result would open included; the view returns on it without
 * showing anything, and its cleanup runs.
 */
export async function settledValue<T>(
  outcome: Promise<HostCommandOutcome<T>>,
): Promise<T> {
  const result = await outcome;
  switch (result.kind) {
    case "settled":
      return result.value;
    case "failed":
      throw result.error;
    case "stale":
      throw new StaleHostCommandError();
    case "busy":
    case "unavailable":
      throw new Error("The Host session cannot take the command now");
  }
}
