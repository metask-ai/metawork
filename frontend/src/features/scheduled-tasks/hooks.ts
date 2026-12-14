import type { ScheduledTaskMutation } from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import { useHostClient } from "../../services/react/host.tsx";
import { settledValue } from "../../services/react/settled-value.ts";

/** The Host requests of scheduled tasks: the narrow port this feature uses. */
type ScheduledTaskHost = Pick<BridgeClient, "scheduledTasks">;

/**
 * The scheduled task commands, as the page awaits them (settledValue). Each
 * reads the committed view again after its result, and after its failure
 * too, in the generation it was sent in. A result of an older generation
 * rejects as stale: the page shows nothing for it and opens no Task, and
 * its busy state still ends.
 */
export function useScheduledTaskCommands() {
  const client: ScheduledTaskHost = useHostClient();
  const command = useHostCommand({ refresh: true, refreshOnError: true });
  const send = <T>(call: () => Promise<T>) => settledValue(command.run(call));
  return {
    create: (input: ScheduledTaskMutation) =>
      send(() => client.scheduledTasks.create(input)),
    update: (id: string, epoch: string, input: ScheduledTaskMutation) =>
      send(() => client.scheduledTasks.update(id, epoch, input)),
    setEnabled: (id: string, epoch: string, enabled: boolean) =>
      send(() => client.scheduledTasks.setEnabled(id, epoch, enabled)),
    runNow: (id: string, epoch: string) =>
      send(() => client.scheduledTasks.runNow(id, epoch)),
    remove: (id: string, epoch: string) =>
      send(() => client.scheduledTasks.delete(id, epoch)),
    recover: (expectedRevision: string) =>
      send(() => client.scheduledTasks.recoverStore(expectedRevision)),
  };
}
