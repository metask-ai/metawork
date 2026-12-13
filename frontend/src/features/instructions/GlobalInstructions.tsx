import type { Ref } from "react";
import { useHostSession } from "../../services/react/host.tsx";
import { GlobalInstructionsSettings } from "./GlobalInstructionsSettings.tsx";
import { useGlobalInstructions } from "./hooks.ts";

/**
 * The Settings page's Instructions section, as the app composes it: the
 * editor of the global instructions file, through the Host, offered while
 * the session is available. `headingRef` is the page's, which focuses the
 * section's heading when it opens.
 */
export function GlobalInstructions({
  headingRef,
}: {
  headingRef?: Ref<HTMLHeadingElement>;
}) {
  const actions = useGlobalInstructions();
  const { unavailable } = useHostSession();
  return (
    <GlobalInstructionsSettings
      actions={actions}
      disabled={unavailable}
      headingRef={headingRef}
    />
  );
}
