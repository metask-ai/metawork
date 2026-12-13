import { useLayoutEffect, useMemo, useRef, useState } from "react";
import type {
  SkillCatalogRefreshResult,
  SkillCatalogView,
  SkillImportEffect,
  SkillImportPreview,
  SkillImportTarget,
  SkillReader,
  SkillReadScope,
  SkillScopeView,
  WorkspaceView,
} from "../../contracts/contracts.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import type { BridgeClient } from "../../services/client.ts";
import {
  useHostCommand,
  type HostCommandOptions,
} from "../../services/react/host-command.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";
import { useHostRead } from "../../services/react/host-read.ts";
import {
  isStaleHostCommand,
  settledValue,
} from "../../services/react/settled-value.ts";

/** The Host requests of Skills: the narrow port this feature uses. */
type SkillHost = Pick<
  BridgeClient,
  | "readSkillScope"
  | "refreshSkillCatalog"
  | "setSkillEnabled"
  | "chooseSkillImport"
  | "prepareSkillImport"
  | "installSkill"
  | "reimportSkill"
  | "uninstallSkill"
  | "uninstallExternalSkill"
  | "retrySkillVerification"
  | "exportSkill"
  | "skillDetail"
>;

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

/** The Skills page's catalog refresh: its request state, and how to ask. */
export type SkillCatalogRefresh = {
  request: { busy: boolean; error: string | null };
  refresh(): Promise<void>;
};

/**
 * Refreshing the personal Skill catalog from the Skills page, one at a
 * time. It reads the committed view after any result and after a failure;
 * a refresh the Host did not accept, or that failed, leaves its message
 * until the next one begins, in the generation it ran in. Its state
 * outlives the page: the app holds it across pages, so leaving the Skills
 * page and coming back still shows it running, or its failure.
 */
export function useSkillCatalogRefresh(): SkillCatalogRefresh {
  const client: SkillHost = useHostClient();
  const { t } = useI18n();
  const { generation } = useHostSession();
  const command = useHostCommand<SkillCatalogRefreshResult>({
    exclusive: true,
    refresh: true,
    refreshOnError: true,
  });
  // The generation a result settled in is the one rendered last: a result
  // of an older one is stale and shows nothing.
  const rendered = useRef(generation);
  useLayoutEffect(() => {
    rendered.current = generation;
  });
  const [failure, setFailure] = useState<{
    generation: string;
    message: string;
  } | null>(null);
  return {
    request: {
      busy: command.pending,
      error: failure?.generation === generation ? failure.message : null,
    },
    refresh: async () => {
      const outcome = await command.run(() => {
        // It begins: what the last one left goes.
        setFailure(null);
        return client.refreshSkillCatalog();
      });
      if (
        outcome.kind === "failed" ||
        (outcome.kind === "settled" && !outcome.value.accepted)
      )
        setFailure({
          generation: rendered.current,
          message: t("skills.catalog_refresh_failed"),
        });
    },
  };
}

type Send<T> = <R extends T>(call: () => Promise<R>) => Promise<R>;

/**
 * Sends commands through one useHostCommand, as the page awaits them
 * (settledValue): a result of an older generation rejects as stale, which
 * the page shows nothing for, and its in-flight state still ends.
 */
function useSend<T>(options: HostCommandOptions<T>): Send<T> {
  const command = useHostCommand(options);
  return (call) => settledValue(command.run(call));
}

/** An install, reimport, uninstall or retry reads it after any result. */
const change: HostCommandOptions<unknown> = {
  refresh: true,
  refreshOnError: true,
};
/** Enabling or disabling reads it after a result, not after a failure. */
const enablement: HostCommandOptions<unknown> = { refresh: true };
/** Choosing an import, exporting and reading a definition read nothing. */
const request: HostCommandOptions<unknown> = {};

/**
 * The commands of the Skills page, as it awaits them. Discarding a
 * prepared import releases what the Host holds for it, as reading's
 * release does: it is sent as it is, with nothing to show after it.
 */
export function useSkillManagementCommands() {
  const client: SkillHost = useHostClient();
  const changed = useSend(change);
  const enabled = useSend(enablement);
  const requested = useSend(request);
  const discardImport = (previewId: string, revision: string) =>
    client.prepareSkillImport(previewId, revision, null);
  return {
    setEnabled: (
      skillPolicyKey: string,
      state: "enabled" | "disabled",
      expectedCatalogRevision: string,
      expectedSelectionRevision: string,
    ) =>
      enabled(() =>
        client.setSkillEnabled(
          { scope: "personal" },
          skillPolicyKey,
          state,
          expectedCatalogRevision,
          expectedSelectionRevision,
        ),
      ),
    chooseImport: (
      kind: "package" | "directory",
      target: SkillImportTarget,
    ) => {
      let chosen: SkillImportPreview | null = null;
      return requested(async () => {
        chosen = await client.chooseSkillImport(kind, target);
        return chosen;
      }).catch((error: unknown) => {
        // Prepared for a generation that has passed: no page shows it, so
        // it is released as the page releases a preview it leaves.
        const prepared: SkillImportPreview | null = chosen;
        if (isStaleHostCommand(error) && prepared?.status === "prepared")
          void discardImport(
            prepared.previewId,
            prepared.preparationRevision,
          ).catch(() => {});
        throw error;
      });
    },
    discardImport,
    install: (
      previewId: string,
      revision: string,
      confirmation: SkillImportEffect,
    ) => changed(() => client.installSkill(previewId, revision, confirmation)),
    reimport: (
      previewId: string,
      revision: string,
      confirmation: SkillImportEffect,
    ) => changed(() => client.reimportSkill(previewId, revision, confirmation)),
    uninstall: (
      target:
        | { installId: string }
        | { skillId: string; expectedCatalogRevision: string },
    ) =>
      changed(() =>
        "installId" in target
          ? client.uninstallSkill(target.installId)
          : client.uninstallExternalSkill(
              target.skillId,
              target.expectedCatalogRevision,
            ),
      ),
    retry: (installId: string) =>
      changed(() => client.retrySkillVerification(installId)),
    exportSkill: (installId: string) =>
      requested(() => client.exportSkill(installId)),
    detail: (installId: string) =>
      requested(() => client.skillDetail(installId)),
  };
}
