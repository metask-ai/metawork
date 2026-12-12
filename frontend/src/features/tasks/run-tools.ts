import { useCallback, useEffect, useSyncExternalStore } from "react";
import type { RunProcessPage } from "../../contracts/contracts.ts";

export type RunToolsLoader = (
  taskId: string,
  runId: string,
  afterOrder: string,
  /** The group's last order: the Host sends nothing after it. */
  throughOrder?: string,
) => Promise<RunProcessPage>;
export type ProcessRange = { firstOrder: string; lastOrder: string };
type GroupPage = {
  revision: string;
  status: "loading" | "ready" | "error";
  entries: RunProcessPage["entries"];
  /** A newer revision is being read; `entries` are still the last ready ones. */
  refreshing?: boolean;
};
/**
 * A streaming Run moves its process revision with every tool event. An open
 * group refreshes at most this often, and keeps showing its last entries
 * while it does, so the reading flow neither flickers nor floods the Host.
 */
export const processGroupRefreshMs = 500;

function revisionBefore(a: string, b: string) {
  try {
    return BigInt(a) < BigInt(b);
  } catch {
    return a !== b;
  }
}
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
  /** The revision each group is reading now. */
  readonly #reading = new Map<string, string>();
  /** When each group last started a read. */
  readonly #started = new Map<string, number>();
  /** The revision whose read last failed, so it is not retried by itself. */
  readonly #failed = new Map<string, string>();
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
      this.#reading.delete(key);
      this.#started.delete(key);
      this.#failed.delete(key);
      this.#listeners.get(key)?.forEach((listener) => listener());
    }
  }
  /** How long an open group waits before its next read. */
  refreshDelay(key: string, now = Date.now()) {
    const started = this.#started.get(key);
    return started === undefined
      ? 0
      : Math.max(0, started + processGroupRefreshMs - now);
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
    const current = this.get(key);
    if (!retry) {
      if (this.#reading.get(key) === revision) return;
      if (this.#failed.get(key) === revision) return;
      if (
        current?.status === "ready" &&
        !current.refreshing &&
        !revisionBefore(current.revision, revision)
      )
        return;
    }
    // Keep the last ready entries on screen until the newer page arrives.
    const previous: GroupPage | undefined =
      current?.status === "ready"
        ? { ...current, refreshing: false }
        : undefined;
    const pending: GroupPage = previous
      ? { ...previous, refreshing: true }
      : { revision, status: "loading", entries: [] };
    this.set(key, pending);
    this.#reading.set(key, revision);
    this.#started.set(key, Date.now());
    let cursor = BigInt(range.firstOrder) - 1n;
    const end = BigInt(range.lastOrder);
    const entries: RunProcessPage["entries"] = [];
    let pageRevision: string | undefined;
    try {
      for (;;) {
        const page = await loader(
          taskId,
          runId,
          String(cursor),
          range.lastOrder,
        );
        if (this.get(key) !== pending) return;
        if (epoch !== undefined && page.securityEpoch !== epoch)
          throw new Error("Process page identity changed");
        if (page.state === "ready") {
          // A newer revision is the latest content and is kept. An older one
          // could restore withdrawn entries, and pages of one read must agree.
          if (
            revisionBefore(page.revision, revision) ||
            (pageRevision !== undefined && page.revision !== pageRevision)
          )
            throw new Error("Process page identity changed");
          pageRevision = page.revision;
        }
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
      this.#failed.delete(key);
      this.set(key, {
        revision: pageRevision ?? revision,
        status: "ready",
        entries,
      });
    } catch {
      if (this.get(key) === pending) {
        this.#failed.set(key, revision);
        this.set(key, previous ?? { revision, status: "error", entries: [] });
      }
    } finally {
      if (this.#reading.get(key) === revision) this.#reading.delete(key);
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
    if (!open) return;
    const delay = cache.refreshDelay(key);
    if (delay === 0) {
      read();
      return;
    }
    const timer = setTimeout(() => read(), delay);
    return () => clearTimeout(timer);
  }, [open, read, cache, key]);
  return {
    // A ready page stays visible while a newer revision is read.
    page:
      open && (page?.revision === revision || page?.status === "ready")
        ? page
        : undefined,
    retry: () => read(true),
  };
}
