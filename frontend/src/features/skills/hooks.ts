import { useMemo } from "react";
import type {
  SkillCatalogView,
  SkillReader,
  SkillReadScope,
  SkillScopeView,
  WorkspaceView,
} from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostClient } from "../../services/react/host.tsx";
import { useHostRead } from "../../services/react/host-read.ts";

/** The Host requests of Skills: the narrow port this feature uses. */
type SkillHost = Pick<BridgeClient, "readSkillScope">;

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

/**
 * One reader's Skill scope, read on demand while `active` (useHostRead): a
 * project's when `workspace` is given, the personal one otherwise. Its
 * reader version reads it again and keeps what is shown meanwhile; a scope
 * the Host answers as unavailable shows as an unavailable catalog, and its
 * reader version announces when it becomes readable. Reading subscribes the
 * reader to the scope on the Host; leaving it, or the generation, releases
 * that, in the fence of the last read. A security epoch change reads the
 * same scope again, which moves the subscription to the new epoch.
 */
export function useSkillScope(
  reader: SkillReader,
  scopeVersion: string,
  active: boolean,
  workspace?: WorkspaceView,
) {
  const client: SkillHost = useHostClient();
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
  const read = useHostRead<SkillScopeView | null>({
    key: target && JSON.stringify(target),
    read: (fence) =>
      client.readSkillScope(
        fence.generation,
        fence.securityEpoch,
        reader,
        target,
      ),
    version: scopeVersion,
    release: (fence) => {
      void client
        .readSkillScope(fence.generation, fence.securityEpoch, reader, null)
        .catch(() => {});
    },
  });
  return {
    error: read.failure ? skillReadErrorMessageId(read.failure.error) : null,
    retry: read.retry,
    view: read.data,
    catalog:
      read.data?.catalog ??
      (read.pending ? loadingCatalog : unavailableCatalog),
  };
}
