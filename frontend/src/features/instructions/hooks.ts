import { useState } from "react";
import type {
  GlobalInstructionsSaveResult,
  GlobalInstructionsView,
} from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import { useHostRead } from "../../services/react/host-read.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import { settledValue } from "../../services/react/settled-value.ts";
import type {
  GlobalInstructionsFile,
  GlobalInstructionsSave,
} from "./GlobalInstructionsSettings.tsx";

/** The Host requests of the instructions: the narrow port this feature uses. */
type InstructionsHost = Pick<BridgeClient, "instructions">;

/**
 * The global instructions file for its editor: the Host's read of it, and
 * its save.
 *
 * The read belongs to its generation and security epoch (useHostRead): a
 * read that answers after either moved is not shown, and the file is read
 * again in the new one, since the old text is Host content of the old one
 * (renderer-bridge-contract.md §2: a new security epoch clears old Host
 * content). A generation knows its security epoch from its first snapshot;
 * until then nothing is read and the editor waits. A reload reads again and
 * the editor waits until it answers.
 *
 * The save, like the read, awaits no committed view: the file is outside
 * the snapshot, and the editor shows what the Host answered. It belongs to
 * the security epoch it began in as well as its generation, so a result of
 * an older one rejects as stale (settledValue) and the editor shows nothing
 * for it.
 */
export function useGlobalInstructions(): {
  file: GlobalInstructionsFile;
  save: GlobalInstructionsSave;
} {
  const client: InstructionsHost = useHostClient();
  const { securityEpoch } = useHostSession();
  const key = securityEpoch === "0" ? null : "global";
  const read = useHostRead<{ view: GlobalInstructionsView }>({
    key,
    // A new object for each read, so the editor tells one read from the next.
    read: async () => ({ view: await client.instructions.readGlobal() }),
  });
  const command = useHostCommand<GlobalInstructionsSaveResult>({
    fence: "securityEpoch",
  });
  // The answer a reload was asked over: until another replaces it, the
  // editor waits for the reload.
  const answered = read.data ?? read.failure;
  const [reloadOver, setReloadOver] = useState<object | null>(null);
  const reloading = answered !== null && answered === reloadOver;
  return {
    file: {
      read: read.data,
      loading: key === null || read.pending || reloading,
      failed: !reloading && read.failure !== null,
      reload() {
        setReloadOver(answered);
        read.retry();
      },
    },
    save: (expectedRevision, text) =>
      settledValue(
        command.run(() =>
          client.instructions.saveGlobal(expectedRevision, text),
        ),
      ),
  };
}
