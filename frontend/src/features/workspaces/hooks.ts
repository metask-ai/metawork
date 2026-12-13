import type { BridgeClient } from "../../services/client.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import type {
  AutomaticWorkspaceRootActions,
  AutomaticWorkspaceRootMutationOutcome,
} from "./AutomaticWorkspaceRootSetting.tsx";

/**
 * The Host requests of the automatic workspace root: the narrow port this
 * feature uses. They stay on the client until the workspaces namespace
 * moves to services/requests whole (plan D13, the workspaces PR).
 */
type AutomaticRootHost = Pick<
  BridgeClient,
  | "chooseAutomaticWorkspaceRoot"
  | "resetAutomaticWorkspaceRoot"
  | "retryAutomaticWorkspaceRoot"
>;

/**
 * The automatic workspace root's commands, for its Settings row. None is
 * sent while the session is unavailable: it answers `false`. A change the
 * Host applied awaits the committed view before it answers; a cancelled
 * choice answers at once; a failure awaits the committed view too, then
 * answers `false`.
 */
export function useAutomaticWorkspaceRootCommands(): AutomaticWorkspaceRootActions {
  const client: AutomaticRootHost = useHostClient();
  const { unavailable, refresh } = useHostSession();
  // The Host result is already committed. A failed follow-up refresh is
  // published by the connection owner, never reported as a failed operation.
  async function refreshCommittedView() {
    await refresh().catch(() => undefined);
  }
  async function mutate(
    invoke: () => Promise<{ outcome: "applied" | "cancelled" }>,
  ): Promise<AutomaticWorkspaceRootMutationOutcome> {
    if (unavailable) return false;
    try {
      const result = await invoke();
      if (result.outcome === "applied") await refreshCommittedView();
      return result.outcome;
    } catch {
      await refresh().catch(() => undefined);
      return false;
    }
  }
  return {
    choose: (expectedGeneration) =>
      mutate(() => client.chooseAutomaticWorkspaceRoot(expectedGeneration)),
    reset: (expectedGeneration) =>
      mutate(() => client.resetAutomaticWorkspaceRoot(expectedGeneration)),
    retry: (expectedGeneration) =>
      mutate(() => client.retryAutomaticWorkspaceRoot(expectedGeneration)),
  };
}
