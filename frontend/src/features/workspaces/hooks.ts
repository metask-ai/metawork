import type { BridgeClient } from "../../services/client.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import type {
  AutomaticWorkspaceRootActions,
  AutomaticWorkspaceRootMutationOutcome,
} from "./AutomaticWorkspaceRootSetting.tsx";

/** The Host requests this feature sends (D13): `metawork.workspaces`. */
type WorkspaceHost = Pick<BridgeClient, "workspaces">;

/**
 * The automatic workspace root's commands, for its Settings row. None is
 * sent while the session is unavailable: it answers `false`. A change the
 * Host applied awaits the committed view before it answers; a cancelled
 * choice answers at once; a failure awaits the committed view too, then
 * answers `false`.
 */
export function useAutomaticWorkspaceRootCommands(): AutomaticWorkspaceRootActions {
  const client: WorkspaceHost = useHostClient();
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
      mutate(() => client.workspaces.chooseAutomaticRoot(expectedGeneration)),
    reset: (expectedGeneration) =>
      mutate(() => client.workspaces.resetAutomaticRoot(expectedGeneration)),
    retry: (expectedGeneration) =>
      mutate(() => client.workspaces.retryAutomaticRoot(expectedGeneration)),
  };
}
