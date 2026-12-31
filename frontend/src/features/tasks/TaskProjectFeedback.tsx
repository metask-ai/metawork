import type { TaskSummary } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";

/**
 * What went wrong with a Task's last project change or pin, under its
 * entry in the Task list, until the person dismisses it.
 */
export function TaskProjectFeedback({ task }: { task: TaskSummary }) {
  const { t } = useI18n();
  const statuses = useStore(feedbackStore);
  const entry = [`task:project:${task.id}`, `task:pin:${task.id}`]
    .map((key) => statuses.entries[key])
    .find((value) => value?.tone === "attention" && !value.dismissed);
  return entry ? (
    <p role="status" className="task-list-empty">
      {t(entry.id, entry.values)}
    </p>
  ) : null;
}
