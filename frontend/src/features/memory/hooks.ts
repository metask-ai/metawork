import type {
  MemoryDeleteResult,
  MemoryListing,
  MemoryNoteView,
  MemoryScopeRef,
  MemorySettingsResult,
  MemoryType,
  MemoryUpdateResult,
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
  /** The last listing the Host answered: a new object for each read. */
  listing: { value: MemoryListing } | null;
  /** A read is awaited: the first one, or one asked for again. */
  loading: boolean;
  /** The last read failed. */
  failed: boolean;
  /** Reads the listing again. */
  reload(): void;
  view(scope: MemoryScopeRef, file: string): Promise<MemoryNoteView>;
  update(
    scope: MemoryScopeRef,
    file: string,
    expectedVersion: string,
    note: { type: MemoryType; description: string; text: string },
  ): Promise<MemoryUpdateResult>;
  remove(
    scope: MemoryScopeRef,
    file: string,
    expectedVersion: string,
  ): Promise<MemoryDeleteResult>;
  setEnabled(enabled: boolean): Promise<MemorySettingsResult>;
};

/**
 * The memory store for Settings: the Host's listing of it, and the edits.
 *
 * Like the global instructions editor (features/instructions/hooks.ts), the
 * read belongs to its generation and security epoch, and nothing is read
 * until the generation knows its security epoch. Every change awaits no
 * committed view: the store is outside the snapshot, so the section shows
 * what the Host answered and reads the listing again. A result of an older
 * generation or security epoch rejects as stale (settledValue).
 */
export function useMemorySettings(): MemorySettingsPort {
  const client: MemoryHost = useHostClient();
  const { securityEpoch } = useHostSession();
  const key = securityEpoch === "0" ? null : "memory";
  const read = useHostRead<{ value: MemoryListing }>({
    key,
    // A new object for each read, so the section tells one read from the next.
    read: async () => ({ value: await client.memory.read() }),
  });
  const command = useHostCommand<unknown>({ fence: "securityEpoch" });
  return {
    listing: read.data,
    loading: key === null || read.pending,
    failed: read.failure !== null,
    reload: () => read.retry(),
    view: (scope, file) =>
      settledValue(command.run(() => client.memory.view(scope, file))),
    update: (scope, file, expectedVersion, note) =>
      settledValue(
        command.run(() =>
          client.memory.update(scope, file, expectedVersion, note),
        ),
      ),
    remove: (scope, file, expectedVersion) =>
      settledValue(
        command.run(() => client.memory.delete(scope, file, expectedVersion)),
      ),
    setEnabled: (enabled) =>
      settledValue(command.run(() => client.memory.setEnabled(enabled))),
  };
}
