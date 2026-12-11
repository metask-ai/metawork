import type { TaskSummary, AppSnapshot } from "../bridge/contracts.ts";

/**
 * A Task participates in active navigation only while its owning Workspace is
 * present in the same canonical snapshot. Workspace removal preserves history
 * but deliberately removes that history from active navigation.
 */
export function navigableTasks(snapshot: AppSnapshot): TaskSummary[] {
  const workspaceIds = new Set(
    snapshot.workspaces.map((workspace) => workspace.id),
  );
  return snapshot.taskIndex.filter((task) =>
    workspaceIds.has(task.workspaceId),
  );
}

export function selectableTask(
  snapshot: AppSnapshot,
  taskId: string,
): TaskSummary | undefined {
  const task = snapshot.taskIndex.find((candidate) => candidate.id === taskId);
  if (
    task &&
    (task.archived ||
      snapshot.workspaces.some(
        (workspace) => workspace.id === task.workspaceId,
      ))
  )
    return task;
}
