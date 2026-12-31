import type {
  RunView,
  TaskView,
  TaskSummary,
  AppSnapshot,
  WaitingInputView,
  WorkspaceView,
} from "../contracts/contracts.ts";
import type { AppState } from "./store.ts";
import { selectableTask } from "./task-visibility.ts";

type TaskNavigation = TaskView | TaskSummary;

export function selectActiveTask(state: AppState): TaskView | null {
  return (
    state.snapshot.tasks.find((task) => task.id === state.activeTaskId) ?? null
  );
}

export function isRunInFlight(task: TaskView | null): boolean {
  return task?.currentRunPhase != null;
}

export function pendingInputContinuation(
  task: TaskView | null,
): RunView | null {
  const run = task?.runs.at(-1);
  return run?.additionalInputs.some((input) => input.state === "continuing")
    ? run
    : null;
}

/**
 * Whether the Task has work in hand: an operation, a continuation or a
 * waiting message. It is what Stop ends.
 */
export function taskHasWork(task: TaskView | null | undefined) {
  return Boolean(
    task?.activeOperation ||
    pendingInputContinuation(task ?? null) ||
    task?.inputSubmissions.some((record) => record.state === "waiting"),
  );
}

/**
 * Whether a turn or a compaction is under way, or a turn is still to go on.
 * Whatever else the Task does or waits for, such as opening its conversation,
 * is for the message that comes next and not ahead of it: only what is named
 * here can put a message in the queue.
 */
export function turnUnderWay(task: TaskView): boolean {
  const operation = task.activeOperation?.kind;
  return (
    operation === "run" ||
    operation === "compact" ||
    pendingInputContinuation(task) !== null
  );
}

/**
 * The waiting message with nothing ahead of it, if any: its Run is what the
 * Task does next. It reads in the conversation, where that Run will, and
 * every other waiting message in the queue above the composer.
 */
export function startingInput(
  task: TaskView | null | undefined,
): WaitingInputView | null {
  if (!task || turnUnderWay(task)) return null;
  return (
    task.inputSubmissions.find((record) => record.state === "waiting") ?? null
  );
}

function activeCompact(task: TaskNavigation) {
  if (!("compacts" in task))
    return task.activeCompactPhase === null
      ? null
      : { phase: task.activeCompactPhase };
  return task.activeOperation?.kind === "compact"
    ? (task.compacts.find(
        (compact) => compact.operationId === task.activeOperation?.id,
      ) ?? null)
    : null;
}

function permissionReviewInProgress(task: TaskNavigation): boolean {
  return (
    task.currentRunPhase === "waiting_ui" &&
    task.permissionReviewState === "reviewing"
  );
}

export function orderedProjects(workspaces: readonly WorkspaceView[]) {
  return workspaces
    .filter(
      (workspace) => workspace.kind === "manual" && workspace.projectEntry,
    )
    .sort((left, right) => {
      const leftOrder = BigInt(left.recentOrder);
      const rightOrder = BigInt(right.recentOrder);
      return rightOrder > leftOrder ? 1 : rightOrder < leftOrder ? -1 : 0;
    });
}

export function orderedTasks<T extends TaskNavigation>(tasks: T[]): T[] {
  return tasks
    .filter((task) => !task.archived)
    .sort((left, right) => {
      const leftOrder = BigInt(left.recentOrder);
      const rightOrder = BigInt(right.recentOrder);
      if (rightOrder !== leftOrder) return rightOrder > leftOrder ? 1 : -1;
      const leftId = BigInt(left.id);
      const rightId = BigInt(right.id);
      return leftId < rightId ? -1 : leftId > rightId ? 1 : 0;
    });
}

export type TaskDisplayState =
  | {
      kind: "phase";
      value: NonNullable<TaskView["currentRunPhase"]>;
    }
  | { kind: "lifecycle"; value: Exclude<TaskView["lifecycle"], "open"> }
  | { kind: "compact_phase"; value: "queued" | "compacting" | "stopping" }
  | { kind: "recovery" }
  | { kind: "archived" }
  | {
      kind: "outcome";
      value: NonNullable<RunView["terminal"]>["outcome"];
    }
  | { kind: "ready" };

export function lastTerminalRun(task: TaskView): RunView | null {
  for (let index = task.runs.length - 1; index >= 0; index -= 1) {
    const run = task.runs[index]!;
    if (run.terminal) return run;
  }
  return null;
}

export function taskDisplayState(task: TaskNavigation): TaskDisplayState {
  if (permissionReviewInProgress(task))
    return { kind: "phase", value: "running" };
  if (task.currentRunPhase)
    return { kind: "phase", value: task.currentRunPhase };
  const compact = activeCompact(task);
  if (
    compact?.phase === "queued" ||
    compact?.phase === "compacting" ||
    compact?.phase === "stopping"
  )
    return { kind: "compact_phase", value: compact.phase };
  if (task.activeOperation?.kind === "restore") return { kind: "recovery" };
  if (task.lifecycle !== "open")
    return { kind: "lifecycle", value: task.lifecycle };
  if (task.archived) return { kind: "archived" };
  const terminal =
    "runs" in task ? lastTerminalRun(task)?.terminal : task.latestTerminal;
  if (terminal) return { kind: "outcome", value: terminal.outcome };
  return { kind: "ready" };
}

export type SearchResult = {
  key: string;
  kind: "task" | "instruction" | "completion";
  taskId: string;
  title: string;
  detail: string;
};

export function searchApp(
  snapshot: AppSnapshot,
  query: string,
): SearchResult[] {
  if (
    !query.trim() ||
    !snapshot.scope.search ||
    snapshot.scope.searchQuery !== query.trim() ||
    snapshot.searchIndex?.stale
  )
    return [];
  return (snapshot.searchIndex?.results ?? []).flatMap((hit) => {
    const task = selectableTask(snapshot, hit.taskId);
    if (!task) return [];
    return [
      {
        key: `${hit.kind}:${hit.taskId}:${hit.runId ?? "title"}:${hit.part}`,
        kind: hit.kind,
        taskId: hit.taskId,
        title: task.title,
        detail: hit.detail,
      },
    ];
  });
}

export function boundedSearchQuery(query: string): string {
  let result = "";
  let bytes = 0;
  const encoder = new TextEncoder();
  for (const codepoint of query) {
    const size = encoder.encode(codepoint).length;
    if (bytes + size > 256) break;
    result += codepoint;
    bytes += size;
  }
  return result;
}
