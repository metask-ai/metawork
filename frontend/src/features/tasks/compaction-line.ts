import type { RunView, TaskView } from "../../contracts/contracts.ts";

/** What the conversation says of a compaction, under the turn it followed. */
export type CompactionLine = "compacting" | "compacted" | "failed";

/**
 * The one line under a turn: what the last compaction after it came to, or
 * that Core compacted by itself during it. A compaction that had nothing to
 * do, or that the user stopped, says nothing. Neither does one whose result
 * the Conversation does not hold: after a restart from an earlier checkpoint
 * the messages it dropped are back.
 */
export function compactionLine(
  compacts: TaskView["compacts"],
  run: Pick<RunView, "id" | "conversationCoverage" | "contextCompacted">,
): CompactionLine | null {
  for (let index = compacts.length - 1; index >= 0; index -= 1) {
    const compact = compacts[index]!;
    if (compact.afterRunId !== run.id) continue;
    switch (compact.phase) {
      case "queued":
      case "compacting":
      case "stopping":
        return "compacting";
      case "compacted":
      case "degraded":
        if (compact.conversationCoverage === "included") return "compacted";
        break;
      case "aborted":
      case "interrupted":
      case "failed":
        if (compact.cause !== "user_cancel") return "failed";
        break;
      case "no_change":
        break;
    }
  }
  return run.contextCompacted && run.conversationCoverage === "included"
    ? "compacted"
    : null;
}
