import type { Ref } from "react";
import { useHostSession } from "../../services/react/host.tsx";
import { MemorySettings } from "./MemorySettings.tsx";
import { useMemorySettings } from "./hooks.ts";

/**
 * The Settings page's Memory section, as the app composes it: the memory
 * store through the Host, offered while the session is available. Each
 * generation and security epoch gets a section of its own, so nothing shown
 * or typed against the old store stays. Settings navigation reaches it once
 * Tasks use memory (docs/ui-design.md, 记忆).
 */
export function Memory({
  headingRef,
}: {
  headingRef?: Ref<HTMLHeadingElement>;
}) {
  const port = useMemorySettings();
  const { generation, securityEpoch, unavailable } = useHostSession();
  return (
    <MemorySettings
      key={`${generation}/${securityEpoch}`}
      port={port}
      disabled={unavailable}
      headingRef={headingRef}
    />
  );
}
