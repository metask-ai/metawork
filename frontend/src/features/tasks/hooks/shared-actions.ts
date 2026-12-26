import type {
  SharedTaskAction,
  TaskSummary,
} from "../../../contracts/contracts.ts";
import { useHostClient } from "../../../services/react/host.tsx";

/**
 * What the user does about a conversation a Task shares. Nothing comes back
 * here: the next view says what came of it, and a lost connection says so
 * itself.
 */
export function useSharedActions() {
  const { tasks } = useHostClient();
  const send = (request: Promise<unknown>) =>
    void request.catch(() => undefined);
  return {
    act: (taskId: string, action: SharedTaskAction) =>
      send(tasks.actOnShared(taskId, action)),
    /** Goes on in MetaWork alone once the shared copy was deleted. */
    keepUnshared: (taskId: string) => send(tasks.keepUnshared(taskId)),
    /** Looks again, or asks for a held deletion again. */
    retry: (task: TaskSummary) =>
      send(
        task.sharedCopy?.deletionHeld
          ? tasks.retrySharedDeletion(task.id)
          : tasks.actOnShared(task.id, "retry"),
      ),
  };
}
