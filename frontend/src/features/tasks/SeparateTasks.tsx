import type { TaskSummary } from "../../contracts/contracts.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useNavigationActions } from "../../stores/react/navigation.ts";
import { TaskSignals } from "./TaskList.tsx";

/** The Tasks a turn started, as the Task list tells of them. */
export function StartedTasks({
  tasks,
  synchronized,
}: {
  tasks: readonly TaskSummary[];
  synchronized: boolean;
}) {
  const navigation = useNavigationActions();
  return tasks.map((task) => (
    <button
      key={task.id}
      type="button"
      className="started-task focus-ring"
      onClick={() => navigation.openTask(task.id)}
    >
      <Icon name="task-list" />
      <span dir="auto">{task.title}</span>
      <TaskSignals task={task} synchronized={synchronized} />
    </button>
  ));
}

/** The Task a separate one was started from, above its conversation. */
export function StartedFrom({
  task,
  tasks,
}: {
  task: TaskSummary | undefined;
  tasks: readonly TaskSummary[];
}) {
  const { t } = useI18n();
  const navigation = useNavigationActions();
  const from = tasks.find((entry) => entry.id === task?.startedBy?.taskId);
  if (!from) return null;
  return (
    <button
      type="button"
      className="started-from focus-ring"
      onClick={() => navigation.openTask(from.id)}
    >
      <Icon name="arrow-left" />
      <span dir="auto">{t("separate.from", { title: from.title })}</span>
    </button>
  );
}
