import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type {
  FileChangeCursor,
  FileChangeDiffResult,
  FileChangeView,
  RunManifest,
  TaskView,
} from "../../contracts/contracts.ts";
import type { FileRequests } from "../../services/requests/files.ts";
import {
  changedFiles,
  orderedFileChanges,
  type ChangedFile,
} from "../../stores/file-change-groups.ts";

/**
 * What is known of a change's lines: not read yet, not readable now, or what
 * was recorded of them, which may be nothing.
 */
export type FileChangeDiffState =
  "unread" | "failed" | { diff: FileChangeDiffResult | null };

/** The turns the review shows: one Run, or every one. */
export type FileChangesScope = string | null;

export type FileChangeFocus = { displayPath: string; requestId: number };

/** A turn that changed files, for the choice of what to review. */
export type FileChangesTurn = { runId: string; fileCount: number };

type FileChangesHost = Pick<FileRequests, "diff" | "changes">;

/** Diffs asked for together; the Host reads them one after another. */
const readsAtOnce = 8;
/** How long an answer waits for the others asked for with it. */
const answersTogetherMs = 50;
/** Beyond this only files that come into view are read. */
const maxReadAhead = 4 * 1024 * 1024;
const maxReadAheadChanges = 400;
/** How long a running turn's change may take to have its lines recorded. */
const recordingMs = 2_000;

/** What the Host said the turns outside the loaded history changed. */
type List = {
  taskId: string;
  runs: ReadonlyMap<string, FileChangeView[]>;
  /** The content version each Run had when the list was asked for. */
  versions: ReadonlyMap<string, string>;
  state: "unread" | "read" | "failed";
};

/**
 * What a Task's turns changed, as the review shows it. The turns whose
 * history is loaded are in the snapshot; the others come from the Host's list
 * of every turn, read while the review shows. Each change's lines are read on
 * their own, the ones in view first.
 *
 * `clear` starts another opening: an answer to an older one is dropped.
 */
export function useFileChanges({
  client,
  task,
  manifest,
  scope,
  opened,
  showing,
  ready,
}: {
  client: FileChangesHost;
  task: TaskView | null;
  manifest: readonly RunManifest[] | undefined;
  scope: FileChangesScope;
  /** There is a review tab for this Task. */
  opened: boolean;
  /** The review is what the panel shows. */
  showing: boolean;
  /** The session takes requests. */
  ready: boolean;
}) {
  const taskId = task?.id ?? null;
  const reads = opened && showing && ready;
  const [opening, setOpening] = useState(0);
  const openingRef = useRef(0);
  const [stored, setList] = useState<List | null>(null);
  const [diffs, setDiffs] = useState<ReadonlyMap<string, FileChangeDiffState>>(
    new Map(),
  );
  /** Files near the visible part, by how far they got: read, then shown. */
  const [near, setNear] = useState<ReadonlySet<string>>(new Set());
  const [shown, setShown] = useState<ReadonlySet<string>>(new Set());
  const [focus, setFocus] = useState<FileChangeFocus | null>(null);
  const focusRequest = useRef(0);
  /** The opening a list is being read for. */
  const listing = useRef(-1);
  /** This opening's reads: what is asked for, and answered but not shown. */
  const reading = useRef({
    asked: new Set<string>(),
    answered: new Map<string, FileChangeDiffState>(),
    timer: 0,
  });
  /** When each change of a running turn that has no lines yet was first seen. */
  const seenAt = useRef(new Map<string, number>());
  const [, settleRecording] = useState(0);

  const clear = useCallback(() => {
    openingRef.current += 1;
    setOpening(openingRef.current);
    window.clearTimeout(reading.current.timer);
    reading.current = { asked: new Set(), answered: new Map(), timer: 0 };
    seenAt.current.clear();
    setList(null);
    setDiffs(new Map());
    setNear(new Set());
    setShown(new Set());
    setFocus(null);
  }, []);
  useEffect(() => {
    if (opened) return clear;
  }, [opened, taskId, clear]);

  /** The Runs the snapshot holds, which are newer than any list. */
  const loaded = useMemo(
    () =>
      new Map(
        (task?.runs ?? []).map((run) => [
          run.id,
          orderedFileChanges(run.fileChanges?.changes ?? []),
        ]),
      ),
    [task],
  );
  const list = stored?.taskId === taskId ? stored : null;
  // A turn that is loaded now may not be later. What it showed last stays
  // until the list is read again.
  useEffect(() => {
    if (!opened || !taskId || !loaded.size) return;
    setList((current) => {
      const kept = current?.taskId === taskId ? current : null;
      return {
        taskId,
        state: kept?.state ?? "unread",
        versions: kept?.versions ?? new Map(),
        runs: new Map([...(kept?.runs ?? []), ...loaded]),
      };
    });
  }, [opened, taskId, loaded]);

  const runIds = useMemo(() => {
    const ids = manifest?.map(({ id }) => id) ?? [];
    // Without a manifest there is only what is loaded.
    return [...new Set([...ids, ...loaded.keys()])].sort((left, right) =>
      BigInt(left) < BigInt(right) ? -1 : 1,
    );
  }, [manifest, loaded]);
  const changesOf = useCallback(
    (runId: string) => loaded.get(runId) ?? list?.runs.get(runId) ?? [],
    [loaded, list],
  );
  /** Some turn that is not loaded is not in the list as it is now. */
  const behind = useMemo(
    () =>
      !!manifest?.some(
        ({ id, contentVersion }) =>
          !loaded.has(id) && list?.versions.get(id) !== contentVersion,
      ),
    [manifest, loaded, list],
  );

  const readList = useCallback(async () => {
    const asked = openingRef.current;
    if (!taskId || listing.current === asked) return;
    listing.current = asked;
    const versions = new Map(
      manifest?.map(({ id, contentVersion }) => [id, contentVersion]),
    );
    const runs = new Map<string, FileChangeView[]>();
    let failed = false;
    try {
      let after: FileChangeCursor | null = null;
      do {
        const page: Awaited<ReturnType<FileChangesHost["changes"]>> =
          await client.changes(taskId, after);
        for (const { runId, changes } of page.runs)
          runs.set(runId, [...(runs.get(runId) ?? []), ...changes]);
        after = openingRef.current === asked ? page.next : null;
      } while (after);
    } catch {
      failed = true;
    }
    if (listing.current === asked) listing.current = -1;
    if (openingRef.current !== asked) return;
    setList((current) => ({
      taskId,
      state: failed ? "failed" : "read",
      runs: failed ? (current?.runs ?? runs) : runs,
      versions: failed ? (current?.versions ?? new Map()) : versions,
    }));
  }, [client, taskId, manifest]);
  useEffect(() => {
    if (reads && behind && list?.state !== "failed") void readList();
  }, [reads, behind, list?.state, readList]);

  const turns = useMemo<FileChangesTurn[]>(
    () =>
      runIds.flatMap((runId) => {
        const changes = changesOf(runId).map((change) => ({ runId, change }));
        return changes.length
          ? [{ runId, fileCount: changedFiles(changes).length }]
          : [];
      }),
    [runIds, changesOf],
  );
  const files = useMemo<ChangedFile[]>(
    () =>
      changedFiles(
        (scope === null ? runIds : [scope]).flatMap((runId) =>
          changesOf(runId).map((change) => ({ runId, change })),
        ),
      ),
    [scope, runIds, changesOf],
  );

  const running = useMemo(
    () =>
      new Set(task?.runs.filter((run) => !run.terminal).map(({ id }) => id)),
    [task],
  );
  /** A running turn names a change just before its lines are recorded. */
  function recording(runId: string, change: FileChangeView): boolean {
    if (change.diffAvailable || !running.has(runId)) return false;
    const seen = seenAt.current.get(change.id);
    return seen === undefined || Date.now() - seen < recordingMs;
  }
  useEffect(() => {
    if (!opened) return;
    let waits = false;
    for (const { changes } of files)
      for (const { runId, change } of changes) {
        if (!recording(runId, change)) continue;
        waits = true;
        if (!seenAt.current.has(change.id))
          seenAt.current.set(change.id, Date.now());
      }
    if (!waits) return;
    const timer = window.setTimeout(
      () => settleRecording((count) => count + 1),
      recordingMs,
    );
    return () => window.clearTimeout(timer);
  }, [opened, files, running]);

  // Answers that come close together show together, and what is read next is
  // chosen again from what is in view by then.
  useEffect(() => {
    if (!reads || !taskId) return;
    const current = reading.current;
    const free = readsAtOnce - current.asked.size;
    if (free <= 0) return;
    let size = 0;
    for (const state of diffs.values())
      if (typeof state === "object") size += state.diff?.content.length ?? 0;
    const inView = files.filter(
      ({ key, changes }) =>
        near.has(key) ||
        changes.some(({ change }) => change.displayPath === focus?.displayPath),
    );
    const ahead = size < maxReadAhead && diffs.size < maxReadAheadChanges;
    const wanted = new Map(
      [...inView, ...(ahead ? files : [])]
        .flatMap(({ changes }) => changes)
        .filter(
          ({ change: { id, diffAvailable } }) =>
            diffAvailable &&
            !diffs.has(id) &&
            !current.asked.has(id) &&
            !current.answered.has(id),
        )
        .map((entry) => [entry.change.id, entry]),
    );
    const show = () => {
      window.clearTimeout(current.timer);
      current.timer = 0;
      const answered = new Map(current.answered);
      current.answered.clear();
      setDiffs((shown) => new Map([...shown, ...answered]));
    };
    const settle = (id: string, state: FileChangeDiffState) => {
      // An answer to an earlier opening is nobody's.
      if (reading.current !== current) return;
      current.asked.delete(id);
      current.answered.set(id, state);
      if (!current.asked.size) show();
      else current.timer ||= window.setTimeout(show, answersTogetherMs);
    };
    for (const { runId, change } of [...wanted.values()].slice(0, free)) {
      current.asked.add(change.id);
      client.diff(taskId, runId, change.id).then(
        (diff) => settle(change.id, { diff }),
        () => settle(change.id, "failed"),
      );
    }
  }, [reads, taskId, opening, files, near, focus, diffs, client]);

  return {
    /** Changes with every new opening of the review. */
    opening,
    scope,
    files,
    /** Every turn that changed files, as far as is known. */
    turns,
    /** What is known of the turns outside the loaded history. */
    listState: behind || !list ? (list?.state ?? "unread") : "read",
    /** Whether `files` is all there is to show. */
    known:
      scope === null
        ? !behind || list?.state === "read"
        : changesOf(scope).length > 0 || !behind,
    stateOf(runId: string, change: FileChangeView): FileChangeDiffState {
      if (change.diffAvailable) return diffs.get(change.id) ?? "unread";
      return recording(runId, change) ? "unread" : { diff: null };
    },
    focus,
    /** Drops what was read, because the review may not show it any more. */
    clear,
    /** Takes the review to a file. */
    focusFile(displayPath: string) {
      focusRequest.current += 1;
      setFocus({ displayPath, requestId: focusRequest.current });
    },
    focusHandled(requestId: number) {
      setFocus((current) =>
        current?.requestId === requestId ? null : current,
      );
    },
    /**
     * A file is near the visible part: its changes are read first, and once
     * they are, its lines are shown for as long as the review is open.
     */
    approach(key: string, read: boolean) {
      (read ? setShown : setNear)((current) =>
        current.has(key) ? current : new Set(current).add(key),
      );
    },
    shows: (key: string) => shown.has(key),
    /** Reads again what of a file could not be read. */
    retry(file: ChangedFile) {
      const again = new Set(
        file.changes
          .map(({ change }) => change.id)
          .filter((id) => {
            const state = diffs.get(id);
            return (
              state === "failed" ||
              (typeof state === "object" &&
                state.diff?.status === "unavailable" &&
                state.diff.reason === "capacity")
            );
          }),
      );
      setDiffs(
        (current) => new Map([...current].filter(([id]) => !again.has(id))),
      );
    },
    retryList() {
      setList((current) => current && { ...current, state: "unread" });
    },
  };
}

export type FileChangesControl = ReturnType<typeof useFileChanges>;
