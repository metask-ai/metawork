import { useCallback, useEffect, useSyncExternalStore } from "react";
import type { RunProcessPage } from "../../bridge/contracts.ts";

export type RunToolsLoader = (
  taskId: string,
  runId: string,
  afterOrder: string,
) => Promise<RunProcessPage>;
export type ProcessRange = { firstOrder: string; lastOrder: string };
type GroupPage = {
  revision: string;
  status: "loading" | "ready" | "error";
  entries: RunProcessPage["entries"];
};
export function runToolsKey(
  taskId: string,
  runId: string,
  epoch: string | undefined,
) {
  return [epoch ?? "", taskId, runId].join(":");
}

/** Open groups read from their own cursor, including thinking records. */
export class RunToolsCache {
  readonly #pages = new Map<string, GroupPage>();
  readonly #listeners = new Map<string, Set<() => void>>();
  get(key: string) {
    return this.#pages.get(key);
  }
  set(key: string, state: GroupPage) {
    this.#pages.set(key, state);
    this.#listeners.get(key)?.forEach((listener) => listener());
  }
  subscribe(key: string, listener: () => void) {
    const listeners = this.#listeners.get(key) ?? new Set();
    this.#listeners.set(key, listeners);
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
      if (!listeners.size) this.#listeners.delete(key);
    };
  }
  retain(taskId: string | undefined, epoch: string | undefined) {
    const prefix = runToolsKey(taskId ?? "", "", epoch);
    for (const key of this.#pages.keys()) {
      if (taskId !== undefined && key.startsWith(prefix)) continue;
      this.#pages.delete(key);
      this.#listeners.get(key)?.forEach((listener) => listener());
    }
  }
  async read(
    loader: RunToolsLoader,
    taskId: string,
    runId: string,
    epoch: string | undefined,
    range: ProcessRange,
    revision: string,
    retry = false,
  ) {
    const key = runToolsKey(taskId, runId, epoch) + ":" + range.firstOrder;
    if (!retry && this.get(key)?.revision === revision) return;
    const loading: GroupPage = { revision, status: "loading", entries: [] };
    this.set(key, loading);
    let cursor = BigInt(range.firstOrder) - 1n;
    const end = BigInt(range.lastOrder);
    const entries: RunProcessPage["entries"] = [];
    let pageRevision: string | undefined;
    try {
      for (;;) {
        const page = await loader(taskId, runId, String(cursor));
        if (this.get(key) !== loading) return;
        if (
          (epoch !== undefined && page.securityEpoch !== epoch) ||
          (pageRevision !== undefined && pageRevision !== page.revision)
        )
          throw new Error("Process page identity changed");
        pageRevision = page.revision;
        if (page.state === "missing") break;
        for (const item of page.entries) {
          const order = BigInt(item.order);
          if (order > cursor && order <= end) entries.push(item);
        }
        if (!page.nextAfterOrder || BigInt(page.nextAfterOrder) >= end) break;
        const next = BigInt(page.nextAfterOrder);
        if (next <= cursor)
          throw new Error("Process page cursor did not advance");
        cursor = next;
      }
      this.set(key, { revision, status: "ready", entries });
    } catch {
      if (this.get(key) === loading)
        this.set(key, { revision, status: "error", entries: [] });
    }
  }
}
export type RunToolSource = {
  taskId: string;
  runId: string;
  securityEpoch?: string;
  loader?: RunToolsLoader;
  cache: RunToolsCache;
  revision: string;
};
export function useProcessGroup(
  source: RunToolSource,
  range: ProcessRange,
  open: boolean,
) {
  const { taskId, runId, securityEpoch, loader, cache, revision } = source;
  const key =
    runToolsKey(taskId, runId, securityEpoch) + ":" + range.firstOrder;
  const subscribe = useCallback(
    (listener: () => void) => cache.subscribe(key, listener),
    [key, cache],
  );
  const get = useCallback(() => cache.get(key), [key, cache]);
  const page = useSyncExternalStore(subscribe, get, get);
  const { firstOrder, lastOrder } = range;
  const read = useCallback(
    (retry = false) => {
      if (loader)
        void cache.read(
          loader,
          taskId,
          runId,
          securityEpoch,
          { firstOrder, lastOrder },
          revision,
          retry,
        );
    },
    [
      cache,
      loader,
      taskId,
      runId,
      securityEpoch,
      firstOrder,
      lastOrder,
      revision,
    ],
  );
  useEffect(() => {
    if (open) read();
  }, [open, read]);
  return {
    page: open && page?.revision === revision ? page : undefined,
    retry: () => read(true),
  };
}
