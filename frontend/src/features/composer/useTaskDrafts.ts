import {
  useCallback,
  useEffect,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";

import type {
  DraftSlot,
  WireNewDraft,
  WireOriginalMessage,
} from "../../contracts/drafts.ts";
import {
  newTaskDraftMoveDecision,
  newTaskDraftSlot,
  persistedDraft,
  persistedNewTaskDraft,
  restoredDraft,
  restoredNewTaskDraft,
  taskDraftSlot,
  type NewTaskDirectory,
  type NewTaskDraftRecord,
} from "./drafts.ts";
import type { HostDraftStore } from "./host-drafts.ts";
import {
  composerDraftHasContent,
  draftWithoutAttachments,
  emptyComposerDraft,
  type ComposerAttachment,
  type ComposerDraft,
} from "./slash.ts";

/** Re-renders when the store learns or sends anything. */
function useDraftStoreVersion(store: HostDraftStore) {
  return useSyncExternalStore(
    useCallback((listener) => store.subscribe(listener), [store]),
    () => store.version,
    () => store.version,
  );
}

function useDrafts(
  store: HostDraftStore,
  activeId: string | null,
  slotOf: (id: string) => DraftSlot,
  readDraft: (id: string) => ComposerDraft,
  writeDraft: (id: string, value: ComposerDraft) => void,
) {
  useDraftStoreVersion(store);
  const [drafts, setDrafts] = useState<Record<string, ComposerDraft>>({});
  const draftsRef = useRef(drafts);
  const activeRef = useRef(activeId);
  activeRef.current = activeId;
  const publish = useCallback((next: Record<string, ComposerDraft>) => {
    draftsRef.current = next;
    setDrafts(next);
  }, []);
  const draft = activeId
    ? (drafts[activeId] ?? readDraft(activeId))
    : emptyComposerDraft();
  // Leaving a slot sends what it still holds instead of waiting.
  useEffect(() => {
    if (!activeId) return;
    const slot = slotOf(activeId);
    return () => store.flush(slot);
  }, [activeId, slotOf, store]);
  /** Whether the active slot's stored draft is known, so it can be edited. */
  const ready = activeId ? store.ready(slotOf(activeId)) : true;
  const getDraft = useCallback(
    (id: string) => draftsRef.current[id] ?? readDraft(id),
    [readDraft],
  );
  const currentDraft = useCallback(
    (expectedId: string | null) => {
      if (!expectedId || expectedId !== activeRef.current) return null;
      return draftsRef.current[expectedId] ?? readDraft(expectedId);
    },
    [readDraft],
  );
  // Validate the frozen target before any effect; update the owned cache
  // synchronously so a second add never reads the previous React render.
  const commitDraft = useCallback(
    (expectedId: string | null, value: ComposerDraft): boolean => {
      if (!expectedId || expectedId !== activeRef.current) return false;
      publish({ ...draftsRef.current, [expectedId]: value });
      writeDraft(expectedId, value);
      return true;
    },
    [publish, writeDraft],
  );
  const updateDraft = useCallback(
    (value: ComposerDraft) => {
      commitDraft(activeRef.current, value);
    },
    [commitDraft],
  );
  const setDraft = useCallback(
    (id: string, value: ComposerDraft) => {
      publish({ ...draftsRef.current, [id]: value });
      writeDraft(id, value);
    },
    [publish, writeDraft],
  );
  const clearDraft = useCallback(
    (id: string) => {
      const next = { ...draftsRef.current };
      delete next[id];
      publish(next);
      writeDraft(id, emptyComposerDraft());
    },
    [publish, writeDraft],
  );
  /**
   * A submission took the draft: the Composer shows it empty at once, and
   * the Host keeps the text until `releaseSubmitted` says how it went.
   */
  const holdSubmitted = useCallback(
    (id: string) => {
      publish({ ...draftsRef.current, [id]: emptyComposerDraft() });
      store.hold(slotOf(id));
    },
    [publish, slotOf, store],
  );
  const releaseSubmitted = useCallback(
    (id: string, accepted: boolean) => {
      store.release(slotOf(id), accepted);
    },
    [slotOf, store],
  );
  const acknowledgeDraft = useCallback(
    (id: string, submitted: ComposerDraft) => {
      const current = getDraft(id);
      if (current === submitted) {
        clearDraft(id);
      } else if (
        current.kind === "multimodal" &&
        submitted.kind === "multimodal"
      ) {
        const sent = new Set(submitted.attachments.map(({ token }) => token));
        const attachments = current.attachments.filter(
          ({ token }) => !sent.has(token),
        );
        if (attachments.length !== current.attachments.length)
          setDraft(
            id,
            attachments.length
              ? { ...current, attachments }
              : draftWithoutAttachments(current, false),
          );
      }
    },
    [getDraft, clearDraft, setDraft],
  );
  const moveDraft = useCallback(
    (from: string, to: string) => {
      if (from === to) return "same" as const;
      const source = draftsRef.current[from] ?? readDraft(from);
      const target = draftsRef.current[to] ?? readDraft(to);
      const decision = newTaskDraftMoveDecision(source, target);
      if (decision === "preserve_both") return decision;
      const next = { ...draftsRef.current };
      delete next[from];
      if (decision === "move") next[to] = source;
      publish(next);
      // The target goes first: an interruption leaves both, never neither.
      if (decision === "move") writeDraft(to, source);
      writeDraft(from, emptyComposerDraft());
      return decision;
    },
    [publish, readDraft, writeDraft],
  );
  const pruneDraftCache = useCallback(
    (validIds: ReadonlySet<string>) => {
      const discarded: ComposerAttachment[] = [];
      for (const [id, value] of Object.entries(draftsRef.current)) {
        if (!validIds.has(id) && value.kind === "multimodal")
          discarded.push(...value.attachments);
      }
      publish(
        Object.fromEntries(
          Object.entries(draftsRef.current).filter(([id]) => validIds.has(id)),
        ),
      );
      return discarded;
    },
    [publish],
  );
  const invalidateAttachments = useCallback(() => {
    const next = { ...draftsRef.current };
    for (const [id, value] of Object.entries(next))
      if (value.kind === "multimodal")
        next[id] = draftWithoutAttachments(value, true);
    publish(next);
  }, [publish]);
  /** Resolves once the slot's stored draft is known. */
  const loadDraft = useCallback(
    async (id: string) => {
      await store.load(slotOf(id));
      return getDraft(id);
    },
    [getDraft, slotOf, store],
  );
  return {
    draft,
    ready,
    getDraft,
    currentDraft,
    commitDraft,
    updateDraft,
    setDraft,
    clearDraft,
    holdSubmitted,
    releaseSubmitted,
    acknowledgeDraft,
    moveDraft,
    pruneDraftCache,
    invalidateAttachments,
    loadDraft,
  };
}

export function useTaskDrafts(
  store: HostDraftStore,
  activeTaskId: string | null,
) {
  const readDraft = useCallback(
    (taskId: string) => {
      const stored = store.peek({ kind: "task", taskId });
      return stored ? restoredDraft(stored.draft) : emptyComposerDraft();
    },
    [store],
  );
  const writeDraft = useCallback(
    (taskId: string, value: ComposerDraft) => {
      const slot = { kind: "task" as const, taskId };
      if (!composerDraftHasContent(value)) {
        store.set(slot, null);
        return;
      }
      const draft = persistedDraft(value);
      // A draft past the Host's limits stays in memory only.
      if (draft) store.set(slot, { draft });
    },
    [store],
  );
  const drafts = useDrafts(
    store,
    activeTaskId,
    taskDraftSlot,
    readDraft,
    writeDraft,
  );

  // The Host deletes a deleted Task's draft itself; this only forgets the
  // ones held in memory.
  const pruneDrafts = useCallback(
    (validTaskIds: readonly string[]) =>
      drafts.pruneDraftCache(new Set(validTaskIds)),
    [drafts.pruneDraftCache],
  );
  /**
   * Sets a Task's draft and resolves once the Host has recorded it, past
   * the debounce (`HostDraftStore.persist`): false when it did not, or when
   * the draft is past the Host's limits and lives in this window only.
   */
  const persistDraft = useCallback(
    async (taskId: string, value: ComposerDraft) => {
      drafts.setDraft(taskId, value);
      const slot = { kind: "task" as const, taskId };
      if (!composerDraftHasContent(value)) return store.persist(slot, null);
      const draft = persistedDraft(value);
      return draft ? store.persist(slot, { draft }) : false;
    },
    [drafts.setDraft, store],
  );

  return { ...drafts, pruneDrafts, persistDraft };
}

export function useNewTaskDrafts(
  store: HostDraftStore,
  activeDraftId: string | null,
) {
  const [records, setRecords] = useState<
    Record<string, Omit<NewTaskDraftRecord, "content">>
  >({});
  const recordsRef = useRef(records);
  const storedRecord = useCallback(
    (id: string) =>
      restoredNewTaskDraft(
        store.peek(newTaskDraftSlot(id)) as WireNewDraft | null,
      ),
    [store],
  );
  const getRecord = useCallback(
    (id: string): Omit<NewTaskDraftRecord, "content"> => {
      const known = recordsRef.current[id];
      if (known) return known;
      const { content: _content, ...rest } = storedRecord(id);
      return rest;
    },
    [storedRecord],
  );
  const write = useCallback(
    (id: string, record: NewTaskDraftRecord) => {
      const value = persistedNewTaskDraft(record);
      // undefined: past the Host's limits, kept in memory only.
      if (value !== undefined) store.set(newTaskDraftSlot(id), value);
    },
    [store],
  );
  const readDraft = useCallback(
    (id: string) => storedRecord(id).content,
    [storedRecord],
  );
  const writeDraft = useCallback(
    (id: string, content: ComposerDraft) => {
      write(id, { ...getRecord(id), content });
    },
    [getRecord, write],
  );
  const drafts = useDrafts(
    store,
    activeDraftId,
    newTaskDraftSlot,
    readDraft,
    writeDraft,
  );
  const setRecordFor = useCallback(
    (id: string, record: Omit<NewTaskDraftRecord, "content">) => {
      const next = { ...recordsRef.current, [id]: record };
      recordsRef.current = next;
      setRecords(next);
      write(id, { ...record, content: drafts.getDraft(id) });
    },
    [drafts.getDraft, write],
  );
  const setDirectoryFor = useCallback(
    (id: string, directory: NewTaskDirectory) => {
      setRecordFor(id, { ...getRecord(id), directory });
    },
    [getRecord, setRecordFor],
  );
  const moveDraft = useCallback(
    (from: string, to: string) => {
      if (from === to) return "same" as const;
      const source = drafts.getDraft(from),
        target = drafts.getDraft(to);
      const sourceDirectory = getRecord(from).directory,
        targetDirectory = getRecord(to).directory;
      const decision = newTaskDraftMoveDecision(
        source,
        target,
        sourceDirectory.kind === "explicit",
        targetDirectory.kind === "explicit",
      );
      if (decision === "preserve_both") return decision;
      if (decision === "move") {
        drafts.setDraft(to, source);
        setDirectoryFor(to, sourceDirectory);
      }
      drafts.clearDraft(from);
      setDirectoryFor(from, { kind: "project_default" });
      return decision;
    },
    [
      drafts.getDraft,
      drafts.setDraft,
      drafts.clearDraft,
      getRecord,
      setDirectoryFor,
    ],
  );
  return {
    ...drafts,
    moveDraft,
    /** Drops the slot: its text, directory and quoted message. */
    discardDraft(id: string) {
      drafts.clearDraft(id);
      const next = { ...recordsRef.current };
      delete next[id];
      recordsRef.current = next;
      setRecords(next);
      store.set(newTaskDraftSlot(id), null);
    },
    directory: activeDraftId
      ? getRecord(activeDraftId).directory
      : ({ kind: "project_default" } as NewTaskDirectory),
    setDirectory: (directory: NewTaskDirectory) => {
      if (activeDraftId) setDirectoryFor(activeDraftId, directory);
    },
    /** The inbox message an active handoff slot may quote. */
    originalMessage: (id: string): WireOriginalMessage | undefined =>
      getRecord(id).originalMessage,
    setOriginalMessage: (id: string, message: WireOriginalMessage) => {
      setRecordFor(id, { ...getRecord(id), originalMessage: message });
    },
    /** Starts a handoff's slot with its first text and the quoted message. */
    startDraft: (
      id: string,
      content: ComposerDraft,
      originalMessage: WireOriginalMessage | undefined,
    ) => {
      const record = {
        directory: { kind: "project_default" } as NewTaskDirectory,
        ...(originalMessage ? { originalMessage } : {}),
      };
      const next = { ...recordsRef.current, [id]: record };
      recordsRef.current = next;
      setRecords(next);
      drafts.setDraft(id, content);
    },
  };
}
