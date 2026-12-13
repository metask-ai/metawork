import { useMemo } from "react";
import type { BridgeClient } from "../../services/client.ts";
import { useHostClient } from "../../services/react/host.tsx";
import type { GlobalInstructionsActions } from "./GlobalInstructionsSettings.tsx";

/** The Host requests of the instructions: the narrow port this feature uses. */
type InstructionsHost = Pick<
  BridgeClient,
  "readGlobalInstructions" | "saveGlobalInstructions"
>;

/**
 * The global instructions file's read and save, for the editor. Stable for
 * the life of the client, so the editor loads once per visit.
 */
export function useGlobalInstructions(): GlobalInstructionsActions {
  const client: InstructionsHost = useHostClient();
  return useMemo(
    () => ({
      read: () => client.readGlobalInstructions(),
      save: (expectedRevision: string, text: string) =>
        client.saveGlobalInstructions(expectedRevision, text),
    }),
    [client],
  );
}
