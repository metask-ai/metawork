import { useCallback, useEffect, useRef, useState } from "react";

import type { AccountView } from "../../contracts/contracts.ts";
import type {
  FileContent,
  KnowledgeChange,
  KnowledgeRefusal,
  ListedFile,
  ListedSpace,
  SpaceChange,
  SpaceMeasure,
  SpaceRemoval,
} from "../../contracts/knowledge.ts";
import type { SpaceDraft } from "../../services/requests/knowledge.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostCommand } from "../../services/react/host-command.ts";
import {
  useHostRead,
  type HostReadState,
} from "../../services/react/host-read.ts";
import { useHostClient, useHostSession } from "../../services/react/host.tsx";

/** The Host requests of knowledge spaces: the narrow port this feature uses. */
type KnowledgeHost = Pick<
  BridgeClient,
  "knowledge" | "attachments" | "onFileDrop"
>;

export type KnowledgeStatus =
  "loading" | "signed_out" | "not_started" | "unavailable" | "ready";

/** What a read shows as; one that lost its turn is no answer either. */
function readStatus(
  read: HostReadState<KnowledgeRefusal | { state: "ready" }>,
): KnowledgeStatus {
  if (read.pending) return "loading";
  const state = read.data?.state ?? "unavailable";
  return state === "superseded" || state === "too_many" ? "unavailable" : state;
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

/**
 * How a change ended. `unavailable` left everything as it was; `unconfirmed`
 * is a deletion the user must first confirm as `removal` says; `uncertain` is
 * one nobody answered for, which is never sent again; `stale` belongs to a
 * connection that is gone.
 */
export type ChangeOutcome = {
  kind: SpaceChange["outcome"] | "unavailable" | "unconfirmed" | "stale";
  message?: string | null;
  removal?: SpaceRemoval;
};

/**
 * What the user changes in their knowledge spaces, and the materials on
 * their way. The caller reads the service again after a change, whatever
 * came of it: only that shows what is so now. Nothing is asked before the
 * spaces are there, which is `ready`. The upload is read about once a
 * second while it runs and the page is open; it goes on without the page.
 */
export function useKnowledgeChanges(accountId: string, ready: boolean) {
  const client: KnowledgeHost = useHostClient();
  const { knowledge } = client;
  const { generation } = useHostSession();
  const page = { generation, accountId };
  const command = useHostCommand<unknown>({ fence: "securityEpoch" });
  async function change(
    call: () => Promise<KnowledgeChange>,
  ): Promise<ChangeOutcome> {
    const result = await command.run(call);
    // An answer that did not come says nothing of what was done.
    if (result.kind === "failed") return { kind: "uncertain" };
    if (result.kind !== "settled") return { kind: "stale" };
    const answer = result.value;
    // `superseded`: what the page showed is no longer so.
    if (answer.state !== "ready")
      return {
        kind: answer.state === "superseded" ? "refused" : "unavailable",
      };
    if ("removal" in answer)
      return { kind: "unconfirmed", removal: answer.removal };
    return { kind: answer.change.outcome, message: answer.change.message };
  }
  /** Null when no answer came. */
  async function ask<T>(call: () => Promise<T>) {
    const result = await command.run(call);
    return result.kind === "settled" ? result.value : null;
  }

  const [tick, setTick] = useState(0);
  const upload = useHostRead({
    key: ready ? accountId : null,
    version: String(tick),
    read: (fence) =>
      knowledge.readUpload({ generation: fence.generation, accountId }),
  });
  const latest = upload.data?.state === "ready" ? upload.data.upload : null;
  const { data, failure } = upload;
  useEffect(() => {
    if (!latest?.running) return;
    const timer = setTimeout(() => setTick((count) => count + 1), 1000);
    return () => clearTimeout(timer);
  }, [data, failure, latest?.running]);
  const readUpload = () => setTick((count) => count + 1);

  // Windows gives a page no paths of what is dropped on it.
  const byPath = client.attachments.inputMode === "native_paths";
  const [dropped, setDropped] = useState<string[]>([]);
  useEffect(() => client.onFileDrop(setDropped), [client, generation]);

  return {
    create: (draft: SpaceDraft) => change(() => knowledge.create(page, draft)),
    edit: (id: string, draft: SpaceDraft) =>
      change(() => knowledge.edit(page, id, draft)),
    remove: (id: string, confirmation: string | null) =>
      change(() => knowledge.remove(page, id, confirmation)),
    removeMaterial: (id: string, path: string, folder: boolean) =>
      change(() => knowledge.removeMaterial(page, id, path, folder)),
    pick: (folder: boolean, paths: string[], more: boolean) =>
      ask(() => knowledge.pickMaterials(page, folder, paths, more)),
    dropped: byPath ? dropped : undefined,
    /** Whether the Host took the materials. */
    beginUpload: async (id: string, picks: string[], links: string[]) => {
      const answer = await ask(() =>
        knowledge.beginUpload(page, id, picks, links),
      );
      readUpload();
      return answer?.state === "ready";
    },
    stopUpload: () =>
      void ask(() => knowledge.stopUpload(page)).then(readUpload),
    upload: latest,
  };
}
