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

export type ReplyVideoItem = {
  target: FileTarget;
  displayPath: string;
  openable?: boolean;
  /** Changes when the turn showed the file again: the video is read again. */
  showing?: string;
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

/** One read of a video: its file, and the showing it was read for. */
function sourceId(item: ReplyVideoItem): string {
  return JSON.stringify([item.target, item.showing]);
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
        setAnswer({ id: identity, preview: value });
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
    asCard: !!preview && previewNotInline(preview),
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
  publish,
  index,
}: {
  id: string;
  load?: FilePreviewLoader;
  frame?: Still;
  publish?: (frame: Still) => void;
  index?: number;
}) {
  const root = useRef<HTMLSpanElement>(null);
  const visible = useVisible(root, "0px");
  const source = useVideoSource(id, visible && !frame ? load : undefined);
  return (
    <span className="reply-video-still" ref={root} aria-hidden="true">
      {frame ? (
        <CoverFrame frame={frame} />
      ) : source.video ? (
        <video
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
        index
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
  const [frame, setFrame] = useState<Still>();
  useEffect(() => {
    if (!near) setFrame(undefined);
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
            id={sourceId(item)}
            load={load}
            frame={frame}
            publish={setFrame}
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
function useVideoCovers(
  ids: string[],
  row: RefObject<HTMLDivElement | null>,
  rail: HTMLDivElement | null,
  load: FilePreviewLoader,
  layout: string,
  playingId?: string,
) {
  const [covers, setCovers] = useState<Map<string, Cover>>(() => new Map());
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
          (key, index) =>
            key !== playingId &&
            !covers.has(key) &&
            (typeof IntersectionObserver === "undefined" || visible.has(index)),
        )
      : undefined;
  const source = useVideoSource(pending ?? "", pending ? load : undefined);
  const remember = useCallback((key: string, cover: Cover) => {
    setCovers((previous) => new Map(previous).set(key, cover));
  }, []);
  const snapshot = (key: string, el: HTMLVideoElement) => {
    const frame = capture(el, true);
    remember(key, frame ? { frame, size: videoSize(el) } : "error");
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
        {frame ? (
          <CoverFrame frame={frame} />
        ) : (
          source?.video && (
            <video
              ref={pauseOnUnmount}
              muted
              playsInline
              preload="auto"
              aria-hidden="true"
              disablePictureInPicture
              src={source.video.src}
              hidden={!size}
              onLoadedData={(event) => onReady(event.currentTarget)}
              onError={source.fail}
            />
          )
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
  } = useVideoCovers(ids, row, rail, load, layout, viewer ? id : undefined);
  const selectedCover = covers.get(id);
  const size = video && ready?.video === video ? ready.size : undefined;
  const playerSize =
    size ??
    (typeof selectedCover === "object" ? selectedCover.size : defaultSize);
  function coverFor(index: number) {
    const key = ids[index];
    const cover = covers.get(key);
    const still = typeof cover === "object" ? cover : undefined;
    if (strip ? cover === "file" : source.asCard && !viewer)
      return <DescribedFileCard {...items[index]} describe={describe} />;
    return (
      <VideoCover
        item={items[index]}
        strip={strip}
        opener={index === selected ? opener : undefined}
        size={strip ? still?.size : size}
        frame={still?.frame}
        source={strip ? (pending === key ? coverSource : undefined) : source}
        failed={strip ? cover === "error" : source.failed}
        onReady={(el) => {
          if (strip) snapshot(key, el);
          else if (video) setReady({ video, size: videoSize(el) });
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
            navigation={
              strip && (
                <MediaChoices
                  items={items}
                  selected={selected}
                  select={select}
                  onRailChange={setRail}
                  disabled={viewer === "close"}
                  render={(_, index) => {
                    const cover = covers.get(ids[index]);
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
                          if (strip && !covers.has(id))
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
                source.failed ? "video_preview.failed" : "file_preview.loading",
              )}
            </p>
          </MediaLightboxPopup>
        </Dialog.Root>
      )}
    </>
  );
}
