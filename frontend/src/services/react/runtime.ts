import { createContext, useContext } from "react";
import type { HostFeedbackPort } from "./host-command.ts";
import type { HostFence } from "./host.tsx";
import { noPending, type PendingEntries } from "./pending-registry.ts";

/**
 * What useHostCommand and useHostRead take from HostProvider beyond the
 * session. R7: internal to services/react; nothing outside it imports this
 * module, so the synchronous fence and the registry are reached only
 * through the shared hooks, which pair them correctly (plan §5.2).
 */
export type HostRuntime = {
  /** The generation and security epoch now, for code after an await. */
  fence(): HostFence;
  /** The command bar port the app layer wired in, if any. */
  feedback(): HostFeedbackPort | null;
  /** Whether `key` is in flight at `at` (pending-registry.ts). */
  isPending(at: HostFence, key: string): boolean;
  /** `securityEpoch` is null for a call fenced by its generation alone. */
  beginPending(
    generation: string,
    key: string,
    securityEpoch: string | null,
  ): void;
  endPending(
    generation: string,
    key: string,
    securityEpoch: string | null,
  ): void;
};

export const HostRuntimeContext = createContext<HostRuntime | null>(null);
export const HostPendingContext = createContext<PendingEntries>(noPending);

/** The runtime of the HostProvider above; its identity never changes. */
export function useHostRuntime(): HostRuntime {
  const runtime = useContext(HostRuntimeContext);
  if (!runtime) throw new Error("Host hooks need a HostProvider above them");
  return runtime;
}

/** The registry entries now, as state: observers render when they change. */
export function useHostPendingEntries(): PendingEntries {
  return useContext(HostPendingContext);
}
