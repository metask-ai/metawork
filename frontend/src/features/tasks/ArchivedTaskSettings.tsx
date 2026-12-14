import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { ArchivedTasks, type ArchivedTasksProps } from "./ArchivedTasks.tsx";

/** What the app gives the archived tasks section. */
export type ArchivedTaskSettingsProps = Omit<
  ArchivedTasksProps,
  "diagnostics" | "synchronized"
>;

/**
 * The Settings page's archived tasks section, as the app composes it. The
 * task list's state and commands (what is pending, the errors, restore and
 * delete) are still the app's and come in; each task shows the diagnostics
 * of its own local feedback, and its actions wait for a synchronized
 * session.
 */
export function ArchivedTaskSettings(props: ArchivedTaskSettingsProps) {
  const { unavailable } = useHostSession();
  const statuses = useStore(feedbackStore);
  return (
    <ArchivedTasks
      {...props}
      diagnostics={Object.fromEntries(
        props.tasks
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
