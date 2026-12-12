import type { ScheduledTaskMutation } from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import {
  useHostCommand,
  type HostCommandOutcome,
} from "../../services/react/host-command.ts";
import { useHostClient } from "../../services/react/host.tsx";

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
 * What the page awaits: the command's value, or its error thrown; a command
 * the session could not take was not sent, and fails. A result of an older
 * generation never arrives: the page that awaits it belongs to that
 * generation (ScheduledTasks keys it by generation), so nothing after its
 * await may run, a Task that Run now would open included.
 */
async function settledValue<T>(
  outcome: Promise<HostCommandOutcome<T>>,
): Promise<T> {
  const result = await outcome;
  switch (result.kind) {
    case "settled":
      return result.value;
    case "failed":
      throw result.error;
    case "stale":
      return new Promise<T>(() => undefined);
    case "busy":
    case "unavailable":
      throw new Error("The Host session cannot take the command now");
  }
}

/**
 * The scheduled task commands. Each reads the committed view again after
 * its result, and after its failure too, in the generation it was sent in.
 */
export function useScheduledTaskCommands() {
  const client: ScheduledTaskHost = useHostClient();
  const command = useHostCommand<unknown>({
    refresh: true,
    refreshOnError: true,
  });
  // One instance serves six result types, and its `run` takes the
  // instance's type: the value goes back to the type of its call.
  const send = <T>(call: () => Promise<T>) =>
    settledValue(command.run(call)) as Promise<T>;
  return {
    create: (input: ScheduledTaskMutation) =>
      send(() => client.createScheduledTask(input)),
    update: (id: string, epoch: string, input: ScheduledTaskMutation) =>
      send(() => client.updateScheduledTask(id, epoch, input)),
    setEnabled: (id: string, epoch: string, enabled: boolean) =>
      send(() => client.setScheduledTaskEnabled(id, epoch, enabled)),
    runNow: (id: string, epoch: string) =>
      send(() => client.runScheduledTaskNow(id, epoch)),
    remove: (id: string, epoch: string) =>
      send(() => client.deleteScheduledTask(id, epoch)),
    recover: (expectedRevision: string) =>
      send(() => client.recoverScheduledTaskStore(expectedRevision)),
  };
}
