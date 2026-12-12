import { useLayoutEffect, type ReactNode } from "react";
import { HostProvider } from "../services/react/host.tsx";
import { feedbackWriter } from "../stores/feedback-writer.ts";
import { snapshotWriter } from "../stores/snapshot-writer.ts";

/**
 * What the App composes around itself: the Host session, and the lifetime of
 * the stores the app layer writes. The stores are module state, so they
 * start and end empty with this provider, the way the App's own state did.
 */
export function AppProvider(props: { children: ReactNode }) {
  useLayoutEffect(() => {
    snapshotWriter.clear();
    feedbackWriter.clear();
    return () => {
      snapshotWriter.clear();
      feedbackWriter.clear();
    };
  }, []);
  return <HostProvider>{props.children}</HostProvider>;
}
