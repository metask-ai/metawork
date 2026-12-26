import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useSyncExternalStore,
} from "react";
import type { RunProcessPage, ToolView } from "../../contracts/contracts.ts";

export type RunToolsLoader = (
  taskId: string,
  runId: string,
  afterOrder: string,
  /** The group's last order: the Host sends nothing after it. */
  throughOrder?: string,
) => Promise<RunProcessPage>;
export type ProcessRange = { firstOrder: string; lastOrder: string };
type GroupPage = {
  /** What was read is at least as new as this. */
  revision: string;
  status: "loading" | "ready" | "error";
  /** The group's calls; its thinking is never shown. */
  entries: ToolView[];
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

/** The calls before the first one still in flight. A call that ended keeps its
 * record, so these are not read again as the Run goes on. */
function ended(calls: readonly ToolView[]): readonly ToolView[] {
  const open = calls.findIndex((call) => call.state === "running");
  return open === -1 ? calls : calls.slice(0, open);
}

/**
 * Open groups read from their own cursor. A group has no bound on its calls,
 * so it is read in pages, and a working Run moves on between them: each page
 * is kept as it came, and the next read goes on from the first call that had
 * not ended.
 */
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
    const end = BigInt(range.lastOrder);
    const entries = [...ended(previous?.entries ?? [])].filter(
      (call) => BigInt(call.order) <= end,
    );
    let cursor = BigInt(entries.at(-1)?.order ?? 0);
    if (cursor === 0n) cursor = BigInt(range.firstOrder) - 1n;
    let pageRevision: string | undefined;
    try {
      // Nothing is left to read where every call had ended and none came.
      while (cursor < end) {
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
          // A newer revision is the latest content and is kept; an older one
          // could take calls back.
          if (revisionBefore(page.revision, pageRevision ?? revision))
            throw new Error("Process page identity changed");
          // The first page is the oldest: a call it shows in flight may have
          // ended by the last one, so the next revision reads on from it.
          pageRevision ??= page.revision;
        }
        if (page.state === "missing") break;
        for (const item of page.entries) {
          const order = BigInt(item.order);
          if ("id" in item && order > cursor && order <= end)
            entries.push(item);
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

/**
 * The records of several groups of one Run, read the way an open group
 * reads them and from the same pages: a group shown open reads nothing
 * twice. A group that just started adds its records once its first page is
 * ready, while the others keep theirs; undefined until any page is ready.
 */
export function useProcessRecords(
  source: RunToolSource,
  ranges: readonly ProcessRange[],
  enabled: boolean,
): ToolView[] | undefined {
  const { taskId, runId, securityEpoch, loader, cache, revision } = source;
  const base = runToolsKey(taskId, runId, securityEpoch);
  const identity = JSON.stringify(
    ranges.map(({ firstOrder, lastOrder }) => [firstOrder, lastOrder]),
  );
  const last = useRef<(GroupPage | undefined)[]>([]);
  const subscribe = useCallback(
    (listener: () => void) => {
      const groups = JSON.parse(identity) as [string, string][];
      const stops = groups.map(([first]) =>
        cache.subscribe(base + ":" + first, listener),
      );
      return () => stops.forEach((stop) => stop());
    },
    [cache, base, identity],
  );
  const get = useCallback(() => {
    const groups = JSON.parse(identity) as [string, string][];
    const pages = groups.map(([first]) => cache.get(base + ":" + first));
    const previous = last.current;
    if (
      pages.length === previous.length &&
      pages.every((page, index) => page === previous[index])
    )
      return previous;
    return (last.current = pages);
  }, [cache, base, identity]);
  const pages = useSyncExternalStore(subscribe, get, get);
  useEffect(() => {
    if (!enabled || !loader) return;
    const timers = (JSON.parse(identity) as [string, string][]).map(
      ([firstOrder, lastOrder]) => {
        const read = () =>
          void cache.read(
            loader,
            taskId,
            runId,
            securityEpoch,
            { firstOrder, lastOrder },
            revision,
          );
        const delay = cache.refreshDelay(base + ":" + firstOrder);
        if (delay === 0) return void read();
        return setTimeout(read, delay);
      },
    );
    return () => timers.forEach((timer) => clearTimeout(timer));
  }, [
    enabled,
    loader,
    cache,
    base,
    identity,
    taskId,
    runId,
    securityEpoch,
    revision,
  ]);
  // Pages already read serve whether or not this reader asks for more.
  return useMemo(() => {
    const ready = pages.filter((page) => page?.status === "ready");
    return ready.length > 0 || pages.length === 0
      ? ready.flatMap((page) => page!.entries)
      : undefined;
  }, [pages]);
}
