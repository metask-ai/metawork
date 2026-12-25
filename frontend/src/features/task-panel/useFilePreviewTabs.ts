import { useEffect, useRef, useState } from "react";
import type {
  FilePreview,
  FileReferenceView,
  FilePreviewLoadOptions,
  FileTarget,
} from "../../contracts/contracts.ts";
import {
  createTaskPanelPreviewTab,
  taskPanelFileTarget,
  type TaskPanelOutputTab,
  type TaskPanelWorkspaceTab,
} from "./task-panel-state.ts";
type FilePreviewIdentity = {
  tabId: string;
  target: FileTarget;
  reference: FileReferenceView;
};
export type FilePreviewTabState =
  | (FilePreviewIdentity & {
      kind: "loading";
    })
  | (FilePreviewIdentity & {
      kind: "ready" | "failed";
      preview: FilePreview;
      /** The file is being read again: `preview` is the read before it. */
      rereading: boolean;
      /** The picture that read gave, which takes over once it is decoded. */
      next?: FilePreview;
    });
type FilePreviewLoader = (
  target: FileTarget,
  options?: FilePreviewLoadOptions,
) => Promise<FilePreview>;

const unreadable: FilePreview = {
  state: "error",
  content: "",
  truncated: false,
  redacted: false,
};

function release(resource: FilePreviewTabState | undefined) {
  if (!resource || resource.kind === "loading") return;
  resource.preview.release?.();
  resource.next?.release?.();
}

async function sameBytes(left: Blob, right: Blob): Promise<boolean> {
  if (left.size !== right.size) return false;
  const step = 4 * 1024 * 1024;
  for (let offset = 0; offset < left.size; offset += step) {
    const [a, b] = await Promise.all(
      [left, right].map(
        async (blob) =>
          new Uint8Array(await blob.slice(offset, offset + step).arrayBuffer()),
      ),
    );
    if (a!.some((byte, index) => byte !== b![index])) return false;
  }
  return true;
}

/**
 * Whether two reads gave the same content. What is shown then stays as it is:
 * a player keeps playing, and nothing is highlighted or decoded again.
 */
async function sameContent(
  shown: FilePreview,
  read: FilePreview,
): Promise<boolean> {
  if (
    shown.state !== "ready" ||
    read.state !== "ready" ||
    shown.content !== read.content ||
    shown.truncated !== read.truncated ||
    shown.redacted !== read.redacted ||
    (shown.image?.version ?? shown.image?.src) !==
      (read.image?.version ?? read.image?.src)
  )
    return false;
  const [played, replayed] = [shown, read].map(
    (preview) => preview.video ?? preview.audio,
  );
  if (!played || !replayed) return played === replayed;
  if (played.version !== undefined || replayed.version !== undefined)
    return played.version === replayed.version;
  const [before, after] = [played.bytes, replayed.bytes];
  return !!before && !!after && sameBytes(before, after);
}

/**
 * What each file tab of the Task panel shows. Opening a file always reads it,
 * whether or not its tab is open; selecting a tab reads nothing. A tab that
 * already shows a result keeps it until the new read settles.
 */
export function useFilePreviewTabs(
  activeTaskId: string | null,
  validTabIds: ReadonlySet<string>,
  load: FilePreviewLoader,
) {
  const [resources, setResourceState] = useState<
    Record<string, FilePreviewTabState>
  >({});
  const resourcesRef = useRef(resources);
  const generations = useRef(new Map<string, number>());
  const controllers = useRef(new Map<string, AbortController>());
  const activeTaskIdRef = useRef(activeTaskId);
  activeTaskIdRef.current = activeTaskId;
  function setResources(
    update: (
      current: Record<string, FilePreviewTabState>,
    ) => Record<string, FilePreviewTabState>,
  ) {
    const next = update(resourcesRef.current);
    resourcesRef.current = next;
    setResourceState(next);
  }
  /** Ends the tab's read under way: its answer no longer applies. */
  function supersede(tabId: string): number {
    controllers.current.get(tabId)?.abort();
    controllers.current.delete(tabId);
    const generation = (generations.current.get(tabId) ?? 0) + 1;
    generations.current.set(tabId, generation);
    return generation;
  }
  function invalidate(tabId: string) {
    supersede(tabId);
    release(resourcesRef.current[tabId]);
  }
  async function read(
    tabId: string,
    target: FileTarget,
    reference: FileReferenceView,
  ) {
    const generation = supersede(tabId);
    const controller = new AbortController();
    controllers.current.set(tabId, controller);
    const isCurrent = () =>
      !controller.signal.aborted &&
      generations.current.get(tabId) === generation &&
      activeTaskIdRef.current === target.taskId;
    const attempt = async () => {
      try {
        return await load(target, {
          signal: controller.signal,
          priority: "interactive",
        });
      } catch {
        return unreadable;
      }
    };
    const identity: FilePreviewIdentity = { tabId, target, reference };
    const show = (resource: FilePreviewTabState) =>
      setResources((current) => ({ ...current, [tabId]: resource }));
    const shown = resourcesRef.current[tabId];
    let kept = shown && shown.kind !== "loading" ? shown.preview : null;
    if (shown && shown.kind !== "loading") {
      shown.next?.release?.();
      show({
        ...identity,
        kind: shown.kind,
        preview: shown.preview,
        rereading: true,
      });
    } else show({ ...identity, kind: "loading" });

    let preview = await attempt();
    if (isCurrent() && preview.reason === "capacity" && kept?.release) {
      // The picture or video still shown may hold the room this read needs.
      kept.release();
      kept = null;
      show({ ...identity, kind: "loading" });
      preview = await attempt();
    }
    const unchanged =
      isCurrent() && kept !== null && (await sameContent(kept, preview));
    if (!isCurrent()) {
      preview.release?.();
      return;
    }
    if (kept && unchanged) {
      preview.release?.();
      show({ ...identity, kind: "ready", preview: kept, rereading: false });
      return;
    }
    if (kept?.image?.valid() && preview.image) {
      show({
        ...identity,
        kind: "ready",
        preview: kept,
        rereading: true,
        next: preview,
      });
      return;
    }
    kept?.release?.();
    show({
      ...identity,
      kind: preview.state === "ready" ? "ready" : "failed",
      preview,
      rereading: false,
    });
  }
  /** The picture read again is decoded, or cannot be: it is shown now. */
  function showNext(tabId: string, next: FilePreview) {
    const resource = resourcesRef.current[tabId];
    if (!resource || resource.kind === "loading" || resource.next !== next)
      return;
    resource.preview.release?.();
    setResources((current) => ({
      ...current,
      [tabId]: {
        ...resource,
        preview: next,
        next: undefined,
        rereading: false,
      },
    }));
  }
  function open(taskId: string, runId: string, reference: FileReferenceView) {
    void read(
      createTaskPanelPreviewTab(taskId, runId, reference).tabId,
      { kind: "reference", taskId, runId, fileReferenceId: reference.id },
      reference,
    );
  }
  function openFile(tab: TaskPanelWorkspaceTab | TaskPanelOutputTab) {
    const target = taskPanelFileTarget(tab);
    if (!target) return;
    void read(tab.tabId, target, {
      id: tab.kind === "output" ? tab.outputId : tab.path,
      title: tab.title,
      displayPath: tab.displayPath,
    });
  }
  function close(tabId: string) {
    invalidate(tabId);
    setResources((current) => {
      if (!(tabId in current)) return current;
      const next = { ...current };
      delete next[tabId];
      return next;
    });
  }
  function clear() {
    for (const controller of controllers.current.values()) controller.abort();
    controllers.current.clear();
    for (const tabId of Object.keys(resourcesRef.current)) invalidate(tabId);
    setResources((current) =>
      Object.keys(current).length === 0 ? current : {},
    );
  }
  useEffect(() => {
    clear();
    return () => {
      for (const controller of controllers.current.values()) controller.abort();
      controllers.current.clear();
      Object.values(resourcesRef.current).forEach(release);
    };
  }, [activeTaskId]);
  useEffect(() => {
    for (const tabId of Object.keys(resourcesRef.current))
      if (!validTabIds.has(tabId)) close(tabId);
  }, [validTabIds]);
  return {
    resources,
    open,
    openFile,
    showNext,
    close,
    clear,
  };
}
