import { useLayoutEffect, type ReactNode } from "react";
import type { HostFeedbackPort } from "../services/react/host-command.ts";
import { HostProvider } from "../services/react/host.tsx";
import type { ShellStatus, StatusAudience } from "../stores/feedback-state.ts";
import { feedbackWriter } from "../stores/feedback-writer.ts";
import { navigationWriter } from "../stores/navigation-writer.ts";
import { snapshotWriter } from "../stores/snapshot-writer.ts";

// useHostCommand's feedback speaks the feedback store's types. services/react
// imports no store, so the layer that wires the port registers them.
declare module "../services/react/host-command.ts" {
  interface HostFeedbackRegister {
    audience: StatusAudience;
    status: ShellStatus;
  }
}

/** The feedback port, as useHostCommand begins and settles its feedback. */
const feedbackPort: HostFeedbackPort = {
  begin(source, audience) {
    const token = feedbackWriter.begin(source, audience);
    return (status, securityEpoch) =>
      feedbackWriter.settle(token, status, securityEpoch);
  },
};

/**
 * What the App composes around itself: the Host session, the feedback it
 * reports to, and the lifetime of the stores the app layer writes. The
 * stores are module state, so they start and end empty with this provider,
 * the way the App's own state did.
 */
export function AppProvider(props: { children: ReactNode }) {
  useLayoutEffect(() => {
    snapshotWriter.clear();
    feedbackWriter.clear();
    navigationWriter.reset();
    return () => {
      snapshotWriter.clear();
      feedbackWriter.clear();
      navigationWriter.reset();
    };
  }, []);
  return <HostProvider feedback={feedbackPort}>{props.children}</HostProvider>;
}
