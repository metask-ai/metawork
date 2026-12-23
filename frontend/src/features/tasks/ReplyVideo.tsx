import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  type RefObject,
} from "react";
import type {
  FilePreview,
  FilePreviewVideo,
  FileTarget,
} from "../../contracts/contracts.ts";
import {
  FileMenuScope,
  useFileMenuTrigger,
} from "../../components/FileMenu.tsx";
import { MediaLightboxPopup } from "../../components/MediaLightboxPopup.tsx";
import { VersionNote } from "../../components/VersionNote.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { useI18n } from "../../i18n/context.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { DescribedFileCard } from "./DescribedFileCard.tsx";
import { fileName } from "./FileCard.tsx";
import { itemSlots, navigateMedia, type MediaSlot } from "./media-grid.ts";
import { MediaChoices } from "./MediaChoices.tsx";
import { MediaStatusTile } from "./MediaStatusTile.tsx";
import {
  menuFile,
  previewNotInline,
  type FileDescriber,
  type FilePreviewLoader,
} from "./reply-files.ts";
import { useFileDescription } from "./useFileDescription.ts";

export type ReplyVideoItem = {
  target: FileTarget;
  displayPath: string;
  openable?: boolean;
  /** A new one is other content: the video is read again. */
  contentVersion?: string | null;
  /** Of an earlier version: opens the file as it is now. */
  onLatest?: (opener: HTMLButtonElement | null) => void;
};
type Options = {
  load: FilePreviewLoader;
  describe?: FileDescriber;
};
type GroupProps = Options & {
  items: ReplyVideoItem[];
  /** The tiles in reading order; by default the items in theirs. */
  slots?: readonly MediaSlot[];
  /** What the group stays across new tiles; by default its first video. */
  identity?: string;
};
type Still = HTMLCanvasElement;
type MediaSize = { width: number; height: number };

/** One read of a video: its file, and the content it is read for. */
function sourceId(item: ReplyVideoItem): string {
  return JSON.stringify([item.target, item.contentVersion ?? null]);
}

/** The grid of a reply's media: each slot a square tile, in order. */
function MediaGrid({
  slots,
  className,
  gridRef,
  tile,
}: {
  slots: readonly MediaSlot[];
  className: string;
  gridRef?: RefObject<HTMLDivElement | null>;
  tile: (item: number) => ReactNode;
}) {
  return (
    <div
      ref={gridRef}
      className={`${className} reply-media-grid`}
      onKeyDown={navigateMedia}
    >
      {slots.map((slot) =>
        "item" in slot ? (
          <div
            key={slot.key}
            className="reply-media-tile"
            data-media-item={slot.item}
          >
            {tile(slot.item)}
          </div>
        ) : (
          <div key={slot.key} className="reply-media-tile">
            <MediaStatusTile kind="video" call={slot.call} />
          </div>
        ),
      )}
    </div>
  );
}

function useVisible(root: RefObject<HTMLElement | null>, margin: string) {
  const [visible, setVisible] = useState(
    typeof IntersectionObserver === "undefined",
  );
  useEffect(() => {
    if (!root.current || typeof IntersectionObserver === "undefined") return;
    const observer = new IntersectionObserver(
      (entries) => setVisible(entries.some((entry) => entry.isIntersecting)),
      { rootMargin: margin },
    );
    observer.observe(root.current);
    return () => observer.disconnect();
  }, [root, margin]);
  return visible;
}

// A single lease owns the blob used by the selected cover and its player.
// A thumbnail drops its lease as soon as its small first frame is available.
function useVideoSource(
  identity: string,
  load: FilePreviewLoader | undefined,
  interactive = false,
) {
  const [answer, setAnswer] = useState<{
    id: string;
    preview?: FilePreview;
    asCard?: boolean;
    fail?: () => void;
  } | null>(null);
  const result = load && answer?.id === identity ? answer : null;
  const preview = result?.preview;
  useEffect(() => {
    setAnswer(null);
    if (!load) return;
    const controller = new AbortController();
    const { signal } = controller;
    let release: (() => void) | undefined;
    let unsubscribe: (() => void) | undefined;
    function dispose() {
      unsubscribe?.();
      unsubscribe = undefined;
      release?.();
      release = undefined;
    }
    const reject = () => {
      dispose();
      if (!signal.aborted) setAnswer({ id: identity });
    };
    const [target] = JSON.parse(identity) as [FileTarget];
    void load(target, {
      signal,
      priority: interactive ? "interactive" : "prefetch",
    }).then((value) => {
      if (signal.aborted) return value.release?.();
      const video = value.video;
      if (!video?.valid()) {
        value.release?.();
        setAnswer({
          id: identity,
          preview: value,
          asCard: previewNotInline(target, value),
        });
        return;
      }
      release = value.release;
      unsubscribe = video.subscribe(reject);
      setAnswer({ id: identity, preview: value, fail: reject });
    }, reject);
    return () => {
      controller.abort();
      dispose();
    };
    // Opening the viewer should not restart an existing cover request.
  }, [identity, load]);

  const video = preview?.video?.valid() ? preview.video : undefined;
  return {
    video,
    asCard: !!result?.asCard,
    failed: !!result && !video,
    fail: result?.fail,
  };
}

function capture(video: HTMLVideoElement, cover = false) {
  const { videoWidth, videoHeight } = video;
  if (!videoWidth || !videoHeight) return;
  const frame = document.createElement("canvas");
  const scale = Math.min(1, 768 / Math.max(videoWidth, videoHeight));
  frame.width = cover ? Math.max(1, Math.round(videoWidth * scale)) : 120;
  frame.height = cover ? Math.max(1, Math.round(videoHeight * scale)) : 120;
  const ctx = frame.getContext("2d");
  if (!ctx) return;
  if (cover) {
    ctx.drawImage(video, 0, 0, frame.width, frame.height);
    return frame;
  }
  const side = Math.min(videoWidth, videoHeight);
  ctx.drawImage(
    video,
    (videoWidth - side) / 2,
    (videoHeight - side) / 2,
    side,
    side,
    0,
    0,
    120,
    120,
  );
  return frame;
}

function CoverFrame({ frame }: { frame: Still }) {
  const draw = useCallback(
    (canvas: HTMLCanvasElement | null) => {
      canvas?.getContext("2d")?.drawImage(frame, 0, 0);
    },
    [frame],
  );
  return (
    <canvas
      ref={draw}
      width={frame.width}
      height={frame.height}
      aria-hidden="true"
    />
  );
}

function VideoStill({
  id,
  load,
  frame,
  stale = false,
  publish,
  index,
}: {
  id: string;
  load?: FilePreviewLoader;
  frame?: Still;
  /** The frame is of earlier content, and stays until this one's is read. */
  stale?: boolean;
  publish?: (frame: Still) => void;
  index?: number;
}) {
  const root = useRef<HTMLSpanElement>(null);
  const visible = useVisible(root, "0px");
  const source = useVideoSource(
    id,
    visible && (!frame || stale) ? load : undefined,
  );
  const shown = stale && source.failed ? undefined : frame;
  return (
    <span className="reply-video-still" ref={root} aria-hidden="true">
      {shown && <CoverFrame frame={shown} />}
      {source.video ? (
        <video
          hidden={!!shown}
          muted
          playsInline
          preload="auto"
          disablePictureInPicture
          src={source.video.src}
          onLoadedData={(event) => {
            const still = capture(event.currentTarget);
            if (still) publish?.(still);
            else source.fail?.();
          }}
          onError={source.fail}
        />
      ) : (
        !shown && index
      )}
      <span className="reply-video-play-mark">
        <Icon name="play" />
      </span>
    </span>
  );
}

function VideoRow({
  item,
  load,
  onOpen,
}: {
  item: ReplyVideoItem;
  load: FilePreviewLoader;
  onOpen?: (opener: HTMLButtonElement) => void;
}) {
  const { t } = useI18n();
  const root = useRef<HTMLDivElement>(null);
  const near = useVisible(root, "240px");
  const id = sourceId(item);
  const [still, setStill] = useState<{ id: string; frame: Still }>();
  useEffect(() => {
    if (!near) setStill(undefined);
  }, [near]);
  const trigger = useFileMenuTrigger(
    menuFile(item.target, item.displayPath, { openable: item.openable }),
  );
  return (
    <div
      ref={root}
      className="reply-video reply-video-thumbnail"
      role="group"
      aria-label={fileName(item.displayPath)}
      {...trigger}
    >
      <button
        type="button"
        className="reply-video-thumbnail-open focus-ring"
        aria-label={t("file_preview.open", { path: item.displayPath })}
        onClick={(event) => onOpen?.(event.currentTarget)}
        disabled={!onOpen}
      >
        {near && (
          <VideoStill
            id={id}
            load={load}
            frame={still?.frame}
            stale={still?.id !== id}
            publish={(frame) => setStill({ id, frame })}
          />
        )}
      </button>
    </div>
  );
}

export function ReplyVideo({
  load,
  describe,
  thumbnail,
  onOpen,
  ...item
}: ReplyVideoItem &
  Options & {
    thumbnail?: boolean;
    onOpen?: (opener: HTMLButtonElement) => void;
  }) {
  if (!thumbnail)
    return <ReplyVideoGroup items={[item]} load={load} describe={describe} />;
  const id = JSON.stringify(item.target);
  return (
    <FileMenuScope className="reply-media" resetKey={id}>
      <VideoRow key={id} item={item} load={load} onOpen={onOpen} />
    </FileMenuScope>
  );
}

/**
 * The videos of a reply, whatever made them: square tiles that wrap, one
 * alone too, with a turn's generations among them (`slots`).
 */
export function ReplyVideoGroup(props: GroupProps) {
  if (!props.items.length && !props.slots?.length) return null;
  return (
    <VideoGroup
      key={props.identity ?? JSON.stringify(props.items[0]?.target ?? null)}
      {...props}
    />
  );
}

function VideoGroup({ items, slots: givenSlots, load, describe }: GroupProps) {
  const root = useRef<HTMLDivElement>(null);
  const near = useVisible(root, "240px");
  const [choice, setChoice] = useState<string>();
  const ids = items.map((item) => JSON.stringify(item.target));
  const slots = givenSlots ?? itemSlots(ids);
  const index = Math.max(0, ids.indexOf(choice ?? ""));
  const id = ids[index];
  return (
    <FileMenuScope
      className="reply-media"
      resetKey={id ?? slots.map((slot) => slot.key).join("\n")}
    >
      <div ref={root}>
        {near && items.length > 0 ? (
          <VideoGallery
            items={items}
            slots={slots}
            ids={items.map(sourceId)}
            selected={index}
            load={load}
            describe={describe}
            select={(next) => setChoice(ids[next])}
          />
        ) : (
          // Tiles keep their places until the covers are near.
          <MediaGrid
            slots={slots}
            className="reply-video-group"
            tile={() => <div className="reply-video reply-video-placeholder" />}
          />
        )}
      </div>
    </FileMenuScope>
  );
}

type Cover = { frame: Still; size: MediaSize } | "file" | "error";
const defaultSize = { width: 16, height: 9 };

function videoSize(video: HTMLVideoElement): MediaSize {
  const { videoWidth: width, videoHeight: height } = video;
  return width && height ? { width, height } : defaultSize;
}

// Watch actual tiles, including those scrolled into the viewer's navigation.
// Decode one cover at a time so an entire row never pins four video blobs.
// A video has one cover, with the read (`ids`) it came from: that of earlier
// content stays until the new one is read.
function useVideoCovers(
  keys: string[],
  ids: string[],
  row: RefObject<HTMLDivElement | null>,
  rail: HTMLDivElement | null,
  load: FilePreviewLoader,
  layout: string,
  playingId?: string,
) {
  const [covers, setCovers] = useState<
    ReadonlyMap<string, { id: string; cover: Cover }>
  >(() => new Map());
  const [visible, setVisible] = useState<Set<number>>(() => new Set());
  const count = ids.length;
  useEffect(() => {
    const list = rail ?? row.current;
    // A video alone keeps its own source for its cover: no stills to read.
    if (count < 2 || !list || typeof IntersectionObserver === "undefined")
      return;
    // The viewer lists the videos alone; the reply's grid has generations
    // among them, and each video's tile names it.
    const positions = new Map<Element, number>(
      rail
        ? Array.from(rail.children, (el, index) => [el, index])
        : Array.from(list.children).flatMap((el): [Element, number][] => {
            const item = el.getAttribute("data-media-item");
            return item === null ? [] : [[el, Number(item)]];
          }),
    );
    const observer = new IntersectionObserver((entries) => {
      setVisible((previous) => {
        const next = new Set(previous);
        for (const entry of entries) {
          const index = positions.get(entry.target);
          if (index === undefined) continue;
          if (entry.isIntersecting) next.add(index);
          else next.delete(index);
        }
        return next;
      });
    });
    for (const element of positions.keys()) observer.observe(element);
    return () => observer.disconnect();
  }, [count, row, rail, layout]);

  const pending =
    count > 1
      ? ids.find(
          (id, index) =>
            id !== playingId &&
            covers.get(keys[index])?.id !== id &&
            (typeof IntersectionObserver === "undefined" || visible.has(index)),
        )
      : undefined;
  const source = useVideoSource(pending ?? "", pending ? load : undefined);
  const remember = useCallback((id: string, cover: Cover) => {
    const [target] = JSON.parse(id) as [FileTarget];
    setCovers((previous) =>
      new Map(previous).set(JSON.stringify(target), { id, cover }),
    );
  }, []);
  const snapshot = (id: string, el: HTMLVideoElement) => {
    const frame = capture(el, true);
    if (frame) remember(id, { frame, size: videoSize(el) });
    // One that plays itself has no need of a still.
    else if (count > 1) remember(id, "error");
  };
  useEffect(() => {
    if (!pending) return;
    if (source.failed) {
      remember(pending, source.asCard ? "file" : "error");
      return;
    }
    if (!source.video) return;
    // A damaged file must not prevent later previews from loading.
    const timer = window.setTimeout(() => remember(pending, "error"), 15000);
    return () => window.clearTimeout(timer);
  }, [pending, source.video, source.failed, source.asCard, remember]);

  return {
    covers,
    snapshot,
    pending,
    source,
  };
}

function pauseOnUnmount(el: HTMLVideoElement | null) {
  if (el) return () => el.pause();
}

function playSelected(el: HTMLVideoElement | null) {
  if (!el) return;
  for (const other of el.ownerDocument.querySelectorAll<HTMLVideoElement>(
    "video[controls]",
  )) {
    if (other !== el && !other.paused) other.pause();
  }
  // Native controls remain available if the webview disallows autoplay.
  void el.play().catch(() => {});
  return () => el.pause();
}

function VideoCover({
  item,
  strip,
  opener,
  size,
  frame,
  source,
  failed,
  onReady,
  onOpen,
}: {
  item: ReplyVideoItem;
  strip: boolean;
  opener?: RefObject<HTMLButtonElement | null>;
  size?: MediaSize;
  frame?: Still;
  source?: ReturnType<typeof useVideoSource>;
  failed: boolean;
  onReady: (el: HTMLVideoElement) => void;
  onOpen: () => void;
}) {
  const { t } = useI18n();
  const trigger = useFileMenuTrigger(
    menuFile(item.target, item.displayPath, { openable: item.openable }),
  );
  const ratio = size ? size.width / size.height : 16 / 9;
  // The player can request a grouped video before its lazy cover is ready.
  const canOpen = !failed && (strip || !!size);
  return (
    <div
      role="group"
      aria-label={fileName(item.displayPath)}
      tabIndex={canOpen ? -1 : 0}
      className="reply-video reply-video-cover focus-ring"
      {...trigger}
    >
      <button
        type="button"
        className="reply-video-open focus-ring"
        ref={opener}
        aria-label={t("file_preview.open", { path: item.displayPath })}
        disabled={!canOpen}
        style={{ "--video-ratio": ratio } as CSSProperties}
        onClick={onOpen}
      >
        {frame && <CoverFrame frame={frame} />}
        {source?.video && (
          <video
            ref={pauseOnUnmount}
            muted
            playsInline
            preload="auto"
            aria-hidden="true"
            disablePictureInPicture
            src={source.video.src}
            hidden={!size || !!frame}
            onLoadedData={(event) => onReady(event.currentTarget)}
            onError={source.fail}
          />
        )}
        {canOpen && (
          <span className="reply-video-play-mark">
            <Icon name="play" />
          </span>
        )}
      </button>
      {failed && <p role="status">{t("video_preview.failed")}</p>}
    </div>
  );
}

function VideoGallery({
  items,
  slots,
  load,
  describe,
  selected,
  select,
  ids,
}: GroupProps & {
  slots: readonly MediaSlot[];
  selected: number;
  select: (index: number) => void;
  ids: string[];
}) {
  const { t } = useI18n();
  const item = items[selected];
  // Several videos keep stills only; one keeps its source to play.
  const strip = items.length > 1;
  const keys = items.map((item) => JSON.stringify(item.target));
  const id = ids[selected];
  const layout = slots.map((slot) => slot.key).join("\n");
  const row = useRef<HTMLDivElement>(null);
  const opener = useRef<HTMLButtonElement>(null);
  const [rail, setRail] = useState<HTMLDivElement | null>(null);
  const [viewer, setViewer] = useState<"open" | "close" | null>(null);
  const trigger = useFileMenuTrigger(
    menuFile(item.target, item.displayPath, { openable: item.openable }),
  );
  // One video keeps its cover source for playback. Groups keep only stills
  // and request the selected file at interactive priority on demand.
  const source = useVideoSource(
    id,
    !strip || viewer ? load : undefined,
    !!viewer,
  );
  const version = useFileDescription(
    viewer && item.target.kind === "outputVersion" ? item.target : null,
    describe,
  )?.version;
  const { video } = source;
  const [ready, setReady] = useState<{
    video: FilePreviewVideo;
    size: MediaSize;
  }>();
  const {
    covers,
    pending,
    snapshot,
    source: coverSource,
  } = useVideoCovers(
    keys,
    ids,
    row,
    rail,
    load,
    layout,
    viewer ? id : undefined,
  );
  function coverOf(index: number): Cover | undefined {
    const known = covers.get(keys[index]);
    // Of earlier content only a still is worth showing.
    return known?.id === ids[index] || typeof known?.cover === "object"
      ? known?.cover
      : undefined;
  }
  const selectedCover = coverOf(selected);
  const size = video && ready?.video === video ? ready.size : undefined;
  const playerSize =
    size ??
    (typeof selectedCover === "object" ? selectedCover.size : defaultSize);
  function coverFor(index: number) {
    const key = ids[index];
    const cover = coverOf(index);
    // A video alone shows itself, once it can.
    const still =
      typeof cover === "object" && (strip || !(size || source.failed))
        ? cover
        : undefined;
    if (strip ? cover === "file" : source.asCard && !viewer)
      return <DescribedFileCard {...items[index]} describe={describe} />;
    return (
      <VideoCover
        item={items[index]}
        strip={strip}
        opener={index === selected ? opener : undefined}
        size={still ? still.size : size}
        frame={still?.frame}
        source={strip ? (pending === key ? coverSource : undefined) : source}
        failed={strip ? cover === "error" : source.failed}
        onReady={(el) => {
          snapshot(key, el);
          if (!strip && video) setReady({ video, size: videoSize(el) });
        }}
        onOpen={() => {
          select(index);
          setViewer("open");
        }}
      />
    );
  }
  return (
    <>
      <MediaGrid
        gridRef={row}
        slots={slots}
        className="reply-video-group"
        tile={coverFor}
      />
      {viewer && (
        <Dialog.Root
          open={viewer === "open"}
          onOpenChange={(open) => {
            if (!open) setViewer("close");
          }}
          onOpenChangeComplete={(open) => {
            if (!open) setViewer(null);
          }}
        >
          <MediaLightboxPopup
            name={fileName(item.displayPath)}
            motion={viewer}
            finalFocus={opener}
            note={
              version && (
                <VersionNote
                  version={version}
                  onLatest={
                    item.onLatest &&
                    (() => {
                      setViewer(null);
                      item.onLatest?.(opener.current);
                    })
                  }
                />
              )
            }
            navigation={
              strip && (
                <MediaChoices
                  items={items}
                  selected={selected}
                  select={select}
                  onRailChange={setRail}
                  disabled={viewer === "close"}
                  render={(_, index) => {
                    const cover = coverOf(index);
                    return (
                      <VideoStill
                        id={ids[index]}
                        index={index + 1}
                        frame={
                          typeof cover === "object" ? cover.frame : undefined
                        }
                      />
                    );
                  }}
                />
              )
            }
            video={
              video
                ? {
                    ...playerSize,
                    content: (
                      <video
                        key={id}
                        ref={viewer === "open" ? playSelected : undefined}
                        src={video.src}
                        controls
                        playsInline
                        aria-label={t("video_preview.label")}
                        disablePictureInPicture
                        controlsList="nodownload noremoteplayback"
                        onLoadedMetadata={(event) =>
                          setReady({
                            video,
                            size: videoSize(event.currentTarget),
                          })
                        }
                        onLoadedData={(event) => {
                          if (strip && covers.get(keys[selected])?.id !== id)
                            snapshot(id, event.currentTarget);
                        }}
                        onError={source.fail}
                        {...trigger}
                      />
                    ),
                  }
                : undefined
            }
          >
            {/* Loading shows no text: only screen readers hear it. */}
            <p
              className={source.failed ? "media-lightbox-state" : "sr-only"}
              role="status"
            >
              {t(
                !source.failed
                  ? "file_preview.loading"
                  : version?.unavailable
                    ? `outputs.version.${version.unavailable}`
                    : "video_preview.failed",
              )}
            </p>
          </MediaLightboxPopup>
        </Dialog.Root>
      )}
    </>
  );
}
