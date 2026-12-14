import type { Ref } from "react";
import { useHostSession } from "../../services/react/host.tsx";
import { GlobalInstructionsSettings } from "./GlobalInstructionsSettings.tsx";
import { useGlobalInstructions } from "./hooks.ts";

/**
 * The Settings page's Instructions section, as the app composes it: the
 * editor of the global instructions file, through the Host, offered while
 * the session is available. Each generation and security epoch gets an
 * editor of its own, so nothing the person saw or typed against the old
 * file stays (plan D9). `headingRef` is the page's, which focuses the
 * section's heading when it opens.
 */
export function GlobalInstructions({
  headingRef,
}: {
  headingRef?: Ref<HTMLHeadingElement>;
}) {
  const { file, save } = useGlobalInstructions();
  const { generation, securityEpoch, unavailable } = useHostSession();
  return (
    <GlobalInstructionsSettings
      key={`${generation}/${securityEpoch}`}
      file={file}
      save={save}
      disabled={unavailable}
      headingRef={headingRef}
    />
  );
}
