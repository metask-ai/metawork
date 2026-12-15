import type { TaskSummary } from "../../contracts/contracts.ts";
import { useHostCommandsPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { ArchivedTasks } from "./ArchivedTasks.tsx";
import { useTaskListContext } from "./hooks/task-list.ts";

/**
 * The Settings page's archived tasks section, as the app composes it. The
 * Task list's state and commands come from the TaskListProvider above: the
 * search, the errors of each archive or restore, restore and delete; a Task
 * is busy while it holds `task:<id>`. Each Task shows the diagnostics of
 * its own local feedback, and its actions wait for a synchronized session.
 */
export function ArchivedTaskSettings({ tasks }: { tasks: TaskSummary[] }) {
  const { unavailable } = useHostSession();
  const statuses = useStore(feedbackStore);
  const pending = useHostCommandsPending();
  const { archive, setArchived, requestDeletion } = useTaskListContext();
  return (
    <ArchivedTasks
      tasks={tasks}
      query={archive.query}
      pending={Object.fromEntries(
        tasks
          .filter((task) => pending(`task:${task.id}`))
          .map((task) => [`task:${task.id}`, "pending"]),
      )}
      errors={archive.errors}
      onQuery={archive.setQuery}
      onRestore={(task) => void setArchived(false, task)}
      onDelete={requestDeletion}
      diagnostics={Object.fromEntries(
        tasks
          .map((task) => [
            task.id,
            Object.values(statuses.entries)
              .filter(
                (entry) =>
                  entry?.local &&
                  entry.audience.scope === "task" &&
                  entry.audience.taskId === task.id &&
                  entry.diagnostic,
              )
              .map((entry) => entry?.diagnostic)
              .join("\n\n"),
          ])
          .filter(([, diagnostic]) => diagnostic),
      )}
      synchronized={!unavailable}
    />
  );
}
