import { useLayoutEffect, type ReactNode } from "react";
import { HostProvider } from "../services/react/host.tsx";
import { snapshotWriter } from "../stores/snapshot-writer.ts";

/**
 * What the App composes around itself: the Host session, and the lifetime of
 * the stores the app layer writes. The snapshot store is module state, so it
 * starts and ends empty with this provider, the way a ref of the App did.
 */
export function AppProvider(props: { children: ReactNode }) {
  useLayoutEffect(() => {
    snapshotWriter.clear();
    return () => snapshotWriter.clear();
  }, []);
  return <HostProvider>{props.children}</HostProvider>;
}
