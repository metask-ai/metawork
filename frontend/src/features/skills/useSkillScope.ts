import { useEffect, useMemo, useRef, useState } from "react";
import type { BridgeClient } from "../../bridge/client.ts";
import type {
  SkillCatalogView,
  SkillReader,
  SkillReadScope,
  SkillScopeView,
  WorkspaceView,
} from "../../bridge/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";

const unavailableCatalog: SkillCatalogView = {
  availability: "unavailable",
  redacted: false,
  revision: null,
  selectionRevision: null,
  skills: [],
  issues: [],
};
const loadingCatalog: SkillCatalogView = {
  ...unavailableCatalog,
  availability: "loading",
};

// Why a readable scope could not be read. Host error names are diagnostics,
// never user text; a name this list does not know reads generically.
function skillReadErrorMessageId(cause: unknown): MessageId {
  switch (cause instanceof Error ? cause.message : cause) {
    case "BridgeCallbackCapacity":
    case "CatalogRequestGenerationExhausted":
    case "OutOfMemory":
    case "ProjectionCapacity":
    case "QueueFull":
    case "SnapshotTooLarge":
      return "skills.read_error.capacity";
    default:
      return "skills.read_error.generic";
  }
}

export function useSkillScope(
  client: BridgeClient,
  reader: SkillReader,
  generation: string,
  securityEpoch: string,
  scopeVersion: string,
  active: boolean,
  workspace?: WorkspaceView,
) {
  const id = workspace?.id;
  const epoch = workspace?.epoch;
  const target = useMemo<SkillReadScope | null>(
    () =>
      active
        ? id && epoch
          ? { kind: "project", workspaceId: id, workspaceEpoch: epoch }
          : { kind: "personal" }
        : null,
    [active, id, epoch],
  );
  const audience = useMemo(
    () => ({ target, generation, securityEpoch }),
    [target, generation, securityEpoch],
  );
  const [result, setResult] = useState<{
    audience: typeof audience;
    view: SkillScopeView | null;
    error: MessageId | null;
  } | null>(null);
  // Re-read redacted fields on a security epoch change while the surface
  // continues to consume the same catalog and its revision pair.
  const readEpoch = useRef(securityEpoch);
  useEffect(() => {
    if (!target) return;
    return () => {
      void client
        .readSkillScope(generation, readEpoch.current, reader, null)
        .catch(() => {});
    };
  }, [client, generation, reader, target]);
  const refresh = useRef<(() => void) | null>(null);
  useEffect(() => {
    const { target, generation, securityEpoch } = audience;
    setResult(null);
    if (!target) return;
    let attached = true;
    let reading = false;
    let dirty = false;
    async function pull() {
      dirty = true;
      if (reading) return;
      reading = true;
      while (attached && dirty) {
        dirty = false;
        readEpoch.current = securityEpoch;
        try {
          const view = await client.readSkillScope(
            generation,
            securityEpoch,
            reader,
            target,
          );
          if (attached) setResult({ audience, view, error: null });
        } catch (cause) {
          if (attached)
            setResult({
              audience,
              view: null,
              error: skillReadErrorMessageId(cause),
            });
        }
      }
      reading = false;
    }
    refresh.current = () => {
      void pull();
    };
    return () => {
      attached = false;
      refresh.current = null;
    };
  }, [client, reader, audience]);
  useEffect(() => {
    refresh.current?.();
  }, [client, reader, audience, scopeVersion]);
  const current = result?.audience === audience ? result : null;
  return {
    target,
    error: current?.error,
    retry: () => refresh.current?.(),
    view: current?.view ?? null,
    // A scope the Host answers as unavailable shows as an unavailable
    // catalog; its reader version announces when it becomes readable.
    catalog:
      current?.view?.catalog ??
      (target && !current ? loadingCatalog : unavailableCatalog),
  };
}
