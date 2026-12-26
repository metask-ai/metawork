import {
  modelOptionId,
  type NewTaskModelOption,
} from "../../stores/new-task-model-selection.ts";
import type { TaskView } from "../../contracts/contracts.ts";

export type TaskModelSelectionPolicy = {
  showsSelector: boolean;
  selectable: boolean;
  pending: boolean;
};

export function taskModelSelectionPolicy(
  task: TaskView | null,
): TaskModelSelectionPolicy {
  if (task?.modelIntent?.state === "outcome_unknown")
    return { showsSelector: true, selectable: false, pending: true };
  switch (task?.modelSelectionAvailability) {
    case "available":
      return { showsSelector: true, selectable: true, pending: false };
    case "catalog_loading":
      return { showsSelector: true, selectable: false, pending: true };
    case "catalog_unavailable":
      return { showsSelector: true, selectable: false, pending: false };
    case "task_unavailable":
    default:
      return { showsSelector: false, selectable: false, pending: false };
  }
}

/**
 * Share the draft's catalog, never its selection or starting preference: the
 * Task's own model shows the Task's effort, the others what they start at.
 */
export function taskModelSelectionState(
  task: TaskView | null,
  options: NewTaskModelOption[],
) {
  const policy = taskModelSelectionPolicy(task);
  const selectedModelId = task?.modelIntent
    ? modelOptionId(task.modelIntent.modelRef)
    : "";
  const selected = task?.reasoningEffort;
  return {
    ...policy,
    options: policy.showsSelector
      ? options.map((option) =>
          selected &&
          option.reasoningEffort &&
          option.selectionId === selectedModelId
            ? {
                ...option,
                reasoningEffort: { ...option.reasoningEffort, selected },
              }
            : option,
        )
      : [],
    selectedModelId,
  };
}
