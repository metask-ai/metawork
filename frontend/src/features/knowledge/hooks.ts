import { useCallback, useRef, useState } from "react";

import type { AccountView } from "../../contracts/contracts.ts";
import type {
  FileContent,
  KnowledgeRefusal,
  ListedFile,
  ListedSpace,
  SpaceMeasure,
} from "../../contracts/knowledge.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import {
  useHostRead,
  type HostReadState,
} from "../../services/react/host-read.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";

/** The Host requests of knowledge spaces: the narrow port this feature uses. */
type KnowledgeHost = Pick<BridgeClient, "knowledge">;

export type KnowledgeStatus =
  "loading" | "signed_out" | "not_started" | "unavailable" | "ready";

/** What a read shows as; one that lost its turn is no answer either. */
function readStatus(
  read: HostReadState<KnowledgeRefusal | { state: "ready" }>,
): KnowledgeStatus {
  if (read.pending) return "loading";
  const state = read.data?.state ?? "unavailable";
  return state === "superseded" ? "unavailable" : state;
}

export type Knowledge = {
  status: KnowledgeStatus;
  spaces: ListedSpace[];
  /** By space; one the service gave no figures for is not in it. */
  measures: ReadonlyMap<string, SpaceMeasure>;
  /** The space being read, once `open` named it. */
  opened: {
    id: string;
    status: KnowledgeStatus;
    files: ListedFile[];
    omitted: number;
  } | null;
  open(id: string | null): void;
  /** Reads the list, and what follows from it, again from the service. */
  reload(): void;
  reloadFiles(): void;
  /** The file looked at, once `inspect` named it. */
  inspected: {
    name: string;
    status: KnowledgeStatus;
    content: FileContent | null;
  } | null;
  inspect(name: string | null): void;
  reloadFile(): void;
  start(): void;
  starting: boolean;
  startFailed: boolean;
};

/**
 * One account's knowledge spaces while the page is open: the list, then its
 * figures, the opened space's files and the file looked at, each read apart
 * so that one that fails takes nothing else with it. The caller mounts it anew for another
 * account. Nothing is asked without an account; whether this one has started
 * is the Host's to say.
 */
export function useKnowledge(
  account: Pick<AccountView, "state" | "accountId">,
): Knowledge {
  const client: KnowledgeHost = useHostClient();
  const { securityEpoch } = useHostSession();
  const { accountId } = account;
  const [openId, setOpenId] = useState<string | null>(null);
  const fresh = useRef(false);
  const list = useHostRead({
    // A generation's first read waits for its security epoch.
    key: accountId === "" || securityEpoch === "0" ? null : accountId,
    read: ({ generation }) => {
      const asked = fresh.current;
      fresh.current = false;
      return client.knowledge.listSpaces(generation, accountId, asked);
    },
  });
  const listed = list.data?.state === "ready" ? list.data : null;
  const spaces = listed?.spaces ?? [];
  const version = listed?.requestId;
  const measures = useHostRead({
    key: spaces.length ? accountId : null,
    version,
    read: ({ generation }) =>
      client.knowledge.readMeasures(generation, accountId),
  });
  const opened = spaces.find((space) => space.id === openId);
  const readable = opened && opened.state !== "unavailable" ? opened.id : null;
  const files = useHostRead({
    key: readable,
    version,
    read: ({ generation }) =>
      client.knowledge.listFiles(generation, accountId, readable ?? ""),
  });
  const [fileName, setFileName] = useState<string | null>(null);
  const file = useHostRead({
    key:
      readable && fileName !== null
        ? JSON.stringify([readable, fileName])
        : null,
    read: ({ generation }) =>
      client.knowledge.readFile(
        generation,
        accountId,
        readable ?? "",
        fileName ?? "",
      ),
  });
  const command = useHostCommand<unknown>({
    exclusive: true,
    fence: "securityEpoch",
  });
  const [startFailed, setStartFailed] = useState(false);
  const { retry } = list;
  const reload = useCallback(() => {
    fresh.current = true;
    retry();
  }, [retry]);
  return {
    status:
      accountId === "" && account.state !== "checking"
        ? "signed_out"
        : accountId === "" || securityEpoch === "0"
          ? "loading"
          : readStatus(list),
    spaces,
    measures: new Map(
      measures.data?.state === "ready"
        ? measures.data.measures.map((measure) => [measure.id, measure])
        : [],
    ),
    opened: opened
      ? {
          id: opened.id,
          status: readable ? readStatus(files) : "unavailable",
          files: files.data?.state === "ready" ? files.data.files : [],
          omitted: files.data?.state === "ready" ? files.data.omitted : 0,
        }
      : null,
    open: setOpenId,
    reload,
    reloadFiles: files.retry,
    inspected:
      readable && fileName !== null
        ? {
            name: fileName,
            status: readStatus(file),
            content: file.data?.state === "ready" ? file.data.content : null,
          }
        : null,
    inspect: setFileName,
    reloadFile: file.retry,
    start: () => {
      setStartFailed(false);
      void command
        .run(() => client.knowledge.start(accountId))
        .then((result) => {
          if (result.kind === "settled" && result.value.outcome === "started")
            retry();
          else if (result.kind === "failed" || result.kind === "settled")
            setStartFailed(true);
        });
    },
    starting: command.pending,
    startFailed,
  };
}
