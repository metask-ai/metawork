import type {
  MemorySettingsResult,
  MemorySwitch,
} from "../../contracts/memory.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import { useHostRead } from "../../services/react/host-read.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import { settledValue } from "../../services/react/settled-value.ts";

/** The Host requests of memory: the narrow port this feature uses. */
type MemoryHost = Pick<BridgeClient, "memory">;

/** What the Settings memory section reads and changes, through the Host. */
export type MemorySettingsPort = {
  /** The last switch state the Host answered: a new object for each read. */
  memory: { value: MemorySwitch } | null;
  /** A read is awaited: the first one, or one asked for again. */
  loading: boolean;
  /** The last read failed. */
  failed: boolean;
  /** Reads the switch again. */
  reload(): void;
  setEnabled(enabled: boolean): Promise<MemorySettingsResult>;
};

/**
 * The memory switch for Settings: the Host's reading of it, and the change.
 *
 * Like the global instructions editor (features/instructions/hooks.ts), the
 * read belongs to its generation and security epoch, and nothing is read
 * until the generation knows its security epoch. A change awaits no
 * committed view: the switch is outside the snapshot, so the section shows
 * what the Host answered and reads the switch again. A result of an older
 * generation or security epoch rejects as stale (settledValue).
 */
export function useMemorySettings(): MemorySettingsPort {
  const client: MemoryHost = useHostClient();
  const { securityEpoch } = useHostSession();
  const key = securityEpoch === "0" ? null : "memory";
  const read = useHostRead<{ value: MemorySwitch }>({
    key,
    // A new object for each read, so the section tells one read from the next.
    read: async () => ({ value: await client.memory.read() }),
  });
  const command = useHostCommand<unknown>({ fence: "securityEpoch" });
  return {
    memory: read.data,
    loading: key === null || read.pending,
    failed: read.failure !== null,
    reload: () => read.retry(),
    setEnabled: (enabled) =>
      settledValue(command.run(() => client.memory.setEnabled(enabled))),
  };
}
