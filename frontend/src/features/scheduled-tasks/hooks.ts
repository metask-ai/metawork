import type { ScheduledTaskMutation } from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";

/** The Host commands of scheduled tasks: the narrow port this feature uses. */
type ScheduledTaskHost = Pick<
  BridgeClient,
  | "createScheduledTask"
  | "updateScheduledTask"
  | "setScheduledTaskEnabled"
  | "runScheduledTaskNow"
  | "deleteScheduledTask"
  | "recoverScheduledTaskStore"
>;

/**
 * The scheduled task commands. Each reads the committed view again after
 * its result, and after its failure too.
 */
export function useScheduledTaskCommands() {
  const client: ScheduledTaskHost = useHostClient();
  const { refresh: refreshSnapshot } = useHostSession();
  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  async function refreshCommittedView() {
    await refreshSnapshot().catch(() => undefined);
  }
  async function commitScheduleMutation<T>(
    mutation: () => Promise<T>,
  ): Promise<T> {
    try {
      const result = await mutation();
      await refreshCommittedView();
      return result;
    } catch (error) {
      await refreshCommittedView();
      throw error;
    }
  }
  return {
    create: (input: ScheduledTaskMutation) =>
      commitScheduleMutation(() => client.createScheduledTask(input)),
    update: (id: string, epoch: string, input: ScheduledTaskMutation) =>
      commitScheduleMutation(() =>
        client.updateScheduledTask(id, epoch, input),
      ),
    setEnabled: (id: string, epoch: string, enabled: boolean) =>
      commitScheduleMutation(() =>
        client.setScheduledTaskEnabled(id, epoch, enabled),
      ),
    runNow: (id: string, epoch: string) =>
      commitScheduleMutation(() => client.runScheduledTaskNow(id, epoch)),
    remove: (id: string, epoch: string) =>
      commitScheduleMutation(() => client.deleteScheduledTask(id, epoch)),
    recover: (expectedRevision: string) =>
      commitScheduleMutation(() =>
        client.recoverScheduledTaskStore(expectedRevision),
      ),
  };
}
