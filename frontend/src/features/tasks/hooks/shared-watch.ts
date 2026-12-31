import { useEffect } from "react";
import type { TaskSummary, TaskView } from "../../../contracts/contracts.ts";
import {
  useHostClient,
  useHostSession,
} from "../../../services/react/host.tsx";

/** What AgentCore looks at in one call. */
const maxRows = 200;

/**
 * Tells the Host which shared conversations the window shows, so that it
 * watches those and no others. Nothing is sent while no Task shares one. A
 * new connection starts with nothing watched, so it is told again.
 */
export function useSharedWatch({
  task,
  tasks,
}: {
  /** The Task on screen, if any. */
  task: TaskView | null;
  /** The Tasks the list shows. */
  tasks: readonly TaskSummary[];
}) {
  const client = useHostClient();
  const { generation, unavailable } = useHostSession();
  const anyShared =
    task?.sharing !== undefined ||
    tasks.some((entry) => entry.sharing !== undefined);
  const screen = task?.sharing ? task.id : null;
  const rows = tasks
    .filter((entry) => entry.sharing && !entry.archived)
    .slice(0, maxRows)
    .map((entry) => entry.id)
    .join(",");
  useEffect(() => {
    if (unavailable || !anyShared) return;
    void client.tasks
      .watchShared(screen, rows === "" ? [] : rows.split(","))
      .catch(() => undefined);
  }, [client, generation, unavailable, anyShared, screen, rows]);
}
