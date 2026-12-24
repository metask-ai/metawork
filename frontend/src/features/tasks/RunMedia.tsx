import { useEffect, useMemo, useRef, useState, type RefObject } from "react";
import type { OutputView, RunProcess } from "../../contracts/contracts.ts";
import { RunFiles } from "./RunFiles.tsx";
import type { MediaSlot } from "./media-grid.ts";
import {
  isMediaCall,
  mediaCall,
  mediaTiles,
  mediaToolKinds,
  type MediaKind,
} from "./media-calls.ts";
import { ReplyAudioGroup } from "./ReplyAudio.tsx";
import { ReplyImageGroup, type ReplyImageItem } from "./ReplyImage.tsx";
import { ReplyVideoGroup, type ReplyVideoItem } from "./ReplyVideo.tsx";
import {
  runOutputTarget,
  type EarlierOutputs,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
} from "./reply-files.ts";
import { useProcessRecords, type RunToolSource } from "./run-tools.ts";

function useNear(root: RefObject<HTMLElement | null>) {
  const [near, setNear] = useState(typeof IntersectionObserver === "undefined");
  useEffect(() => {
    if (!root.current || typeof IntersectionObserver === "undefined") return;
    const observer = new IntersectionObserver(
      (entries) => setNear(entries.some((entry) => entry.isIntersecting)),
      { rootMargin: "240px" },
    );
    observer.observe(root.current);
    return () => observer.disconnect();
  }, [root]);
  return near;
}

/**
 * A turn's one component of images, of videos or of audio. Each generation
 * holds a tile, of audio a row, from the moment it starts, in the order the
 * calls started; its file takes that place once saved. While the turn works a failed or stopped call
 * says why in its tile; once it ended only files remain.
 *
 * The calls come from the Tool records of the groups that ran them, read
 * like an open group's. A finished turn reads them only to order two or
 * more files, once the component is near.
 */
export function RunMedia({
  kind,
  taskId,
  runId,
  outputs,
  earlier,
  segments,
  toolSource,
  active,
  enabled,
  describe,
  load,
  loadThumbnail,
}: {
  kind: MediaKind;
  taskId: string;
  runId: string;
  outputs: readonly OutputView[];
  earlier?: EarlierOutputs;
  segments: RunProcess["segments"];
  toolSource: RunToolSource;
  active: boolean;
  enabled: boolean;
  describe?: FileDescriber;
  load?: FilePreviewLoader;
  loadThumbnail?: FileThumbnailLoader;
}) {
  const root = useRef<HTMLDivElement>(null);
  const near = useNear(root);
  const tool = mediaToolKinds[kind];
  const ranges = segments.filter(
    (segment) =>
      (segment.tools[tool] ?? 0) > 0 || segment.running?.kind === tool,
  );
  const records = useProcessRecords(
    toolSource,
    ranges,
    ranges.length > 0 && (active || (near && outputs.length > 1)),
  );
  const calls = useMemo(
    () =>
      records?.flatMap((entry) =>
        "id" in entry && isMediaCall(entry, kind) ? [mediaCall(entry)] : [],
      ) ?? null,
    [records, kind],
  );
  const tiles = mediaTiles(outputs, calls, !active);
  const items: (ReplyImageItem & ReplyVideoItem)[] = [];
  const slots: MediaSlot[] = tiles.map((tile) => {
    if ("call" in tile) return tile;
    const { output } = tile;
    const target = runOutputTarget(taskId, runId, output.id, earlier);
    items.push({
      target,
      displayPath: output.displayPath,
      openable: output.open !== undefined,
      contentVersion: output.contentVersion,
      onLatest:
        target.kind === "outputVersion" && earlier?.openLatest
          ? (opener) => earlier.openLatest?.(output.id, opener)
          : undefined,
    });
    return { key: tile.key, item: items.length - 1 };
  });
  const identity = `${runId}:${kind}`;
  const Played = kind === "audio" ? ReplyAudioGroup : ReplyVideoGroup;
  return (
    <div ref={root} className="run-media" data-media={kind}>
      {kind === "image" ? (
        <ReplyImageGroup
          identity={identity}
          items={items}
          slots={slots}
          enabled={enabled}
          load={load}
          loadThumbnail={loadThumbnail}
          describe={describe}
        />
      ) : load && enabled ? (
        <Played
          identity={identity}
          items={items}
          slots={slots}
          load={load}
          describe={describe}
        />
      ) : (
        // A file that cannot play now still names itself as a card.
        <RunFiles
          taskId={taskId}
          runId={runId}
          outputs={tiles.flatMap((tile) =>
            "output" in tile ? [tile.output] : [],
          )}
          earlier={earlier}
          enabled={enabled}
          describe={describe}
          load={load}
          loadThumbnail={loadThumbnail}
        />
      )}
    </div>
  );
}
