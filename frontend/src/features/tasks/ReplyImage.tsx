import {
  useCallback,
  useEffect,
  useRef,
  useState,
  type CSSProperties,
  type RefObject,
} from "react";
import {
  maxFittedImagePixels,
  maxFittedImageSide,
} from "../../contracts/contracts.ts";
import type {
  FilePreview,
  FileTarget,
  MediaThumbnailResult,
  PreviewSourceSize,
} from "../../contracts/contracts.ts";
import {
  FileMenuScope,
  useFileMenuTrigger,
} from "../../components/FileMenu.tsx";
import {
  originalImageCopy,
  withinWebView,
} from "../../components/preview-image-copy.ts";
import { PreviewImageView } from "../../components/PreviewImageView.tsx";
import { useI18n } from "../../i18n/context.ts";
import { MediaLightbox } from "../../components/MediaLightbox.tsx";
import { MediaChoices } from "./MediaChoices.tsx";
import { fileName } from "./FileCard.tsx";
import { DescribedFileCard } from "./DescribedFileCard.tsx";
import {
  menuFile,
  previewNotInline,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
} from "./reply-files.ts";

import { itemSlots, navigateMedia, type MediaSlot } from "./media-grid.ts";
import { MediaStatusTile } from "./MediaStatusTile.tsx";

type MediaSize = { width: number; height: number };
/** The last picture a tile decoded, and the read it came from. */
type DecodedPicture = MediaSize & { request: string };

export type ReplyImageItem = {
  target: FileTarget;
  displayPath: string;
  size?: MediaSize;
  openable?: boolean;
  /** A new one is other content: the picture is read again. */
  contentVersion?: string | null;
};

type ImageOptions = {
  enabled: boolean;
  /** The viewer tier: the original, or the Host's fit of one past the limits. */
  load?: FilePreviewLoader;
  /** What the picture shows in place: the Host's reduced image of it. */
  loadThumbnail?: FileThumbnailLoader;
  describe?: FileDescriber;
};

/** A picture shown in place, with its original's size when the Host gave it. */
type Picture = FilePreview & { source?: PreviewSourceSize | null };

function reducedPicture(result: MediaThumbnailResult): Picture {
  const empty = { content: "", truncated: false, redacted: false };
  switch (result.state) {
    case "ready":
      return {
        ...empty,
        state: "ready",
        image: result.image,
        release: result.release,
        source: result.source,
      };
    case "capacity":
      return { ...empty, state: "error", reason: "capacity" };
    case "unsupported":
      return {
        ...empty,
        state: "unsupported",
        ...(result.reason ? { reason: result.reason } : {}),
      };
    default:
      return { ...empty, state: result.state };
  }
}

type ImageProps = ReplyImageItem &
  ImageOptions & {
    onOpen?: (opener: HTMLButtonElement) => void;
    thumbnail?: boolean;
  };

/** A row of the side panel's list. A reply's tiles are squares in CSS. */
const thumbnailBounds = { width: 48, height: 36 };

function thumbnailBox(size: MediaSize): CSSProperties {
  const scale = Math.min(
    1,
    thumbnailBounds.width / size.width,
    thumbnailBounds.height / size.height,
  );
  return {
    width: `${Math.max(1, Math.round(size.width * scale))}px`,
    aspectRatio: `${size.width} / ${size.height}`,
  };
}

/**
 * The size the viewer tier delivers an original at, as its sides tell: its own,
 * or about that of the Host's fit. One past the limits by its bytes alone comes
 * smaller, in the same shape.
 */
function deliveredSize(original: MediaSize): MediaSize {
  if (withinWebView(original)) return original;
  const { width, height } = original;
  const scale = Math.min(
    maxFittedImageSide / Math.max(width, height),
    Math.sqrt(maxFittedImagePixels / (width * height)),
  );
  return {
    width: Math.max(1, Math.round(width * scale)),
    height: Math.max(1, Math.round(height * scale)),
  };
}

const failure: Picture = {
  state: "error",
  content: "",
  truncated: false,
  redacted: false,
};

/** One read of a picture: its file, where it is, the content, and the try. */
function imageRequest(item: ReplyImageItem, attempt: number): string {
  return JSON.stringify([
    item.target,
    item.displayPath,
    item.contentVersion ?? null,
    attempt,
  ]);
}

// The inline picture and the viewer's thumbnail share one prefetch lease of
// the Host's reduced image.
function ImageRequest({
  id,
  load,
  root,
  viewerRail,
  index,
  grid,
  layout,
  publish,
  makeRoom,
}: {
  /** The read, which no other has. */
  id: string;
  load?: FileThumbnailLoader;
  root: RefObject<HTMLDivElement | null>;
  viewerRail: HTMLDivElement | null;
  index: number;
  grid: boolean;
  /** The grid's tiles, by key, in order. */
  layout: string;
  publish: (request: string, value?: Picture) => void;
  /** Lets go of the picture this one is to replace, if there is one. */
  makeRoom: (request: string) => boolean;
}) {
  const [visible, setVisible] = useState(
    typeof IntersectionObserver === "undefined",
  );
  const asCard = useRef(false);
  useEffect(() => {
    if (typeof IntersectionObserver === "undefined") return;
    const node = grid
      ? root.current?.querySelector(`:scope > [data-media-item="${index}"]`)
      : root.current;
    if (!node) return;
    const visibleNodes = new Set<Element>();
    const observer = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) visibleNodes.add(entry.target);
          else visibleNodes.delete(entry.target);
        }
        setVisible(visibleNodes.size > 0);
      },
      { rootMargin: "240px" },
    );
    observer.observe(node);
    const choice = viewerRail?.children[index];
    if (grid && choice) observer.observe(choice);
    return () => observer.disconnect();
    // A tile that moved or took a generation's place is a new element.
  }, [index, root, viewerRail, grid, layout]);

  useEffect(() => {
    if (!visible || !load || asCard.current) return;
    let owned: Picture | undefined;
    function release() {
      const previous = owned;
      owned = undefined;
      previous?.release?.();
    }
    const controller = new AbortController();
    const { signal } = controller;
    const [target] = JSON.parse(id) as [FileTarget];
    const read = () => load(target, { signal, priority: "prefetch" });
    async function readWithRoom() {
      const result = await read();
      // The picture still shown may hold the room this one needs.
      return result.state === "capacity" && !signal.aborted && makeRoom(id)
        ? read()
        : result;
    }
    void readWithRoom().then(
      (result) => {
        const value = reducedPicture(result);
        if (signal.aborted) return value.release?.();
        if (previewNotInline(value)) {
          asCard.current = true;
          value.release?.();
          publish(id, value);
          return;
        }
        owned = value;
        publish(id, { ...value, release });
      },
      () => {
        if (!signal.aborted) publish(id, failure);
      },
    );
    return () => {
      controller.abort();
      if (!asCard.current) publish(id);
      release();
    };
  }, [visible, id, load, publish, makeRoom]);
  return null;
}

export function ReplyImage({
  target,
  displayPath,
  size,
  openable,
  contentVersion,
  ...options
}: ImageProps) {
  return (
    <ReplyImageGroup
      items={[{ target, displayPath, size, openable, contentVersion }]}
      {...options}
    />
  );
}

/**
 * The images of a reply, whatever made them: square tiles that wrap, one
 * alone too. A turn's group also holds the tiles of its generations
 * (`slots`). The viewer steps through the images.
 */
export function ReplyImageGroup(
  props: ImageOptions & {
    items: ReplyImageItem[];
    /** The tiles in reading order; by default the items in theirs. */
    slots?: readonly MediaSlot[];
    /** What the group stays across new tiles; by default its first image. */
    identity?: string;
    /** One row of the side panel's list, which opens a tab instead. */
    thumbnail?: boolean;
    onOpen?: ImageProps["onOpen"];
  },
) {
  if (!props.items.length && !props.slots?.length) return null;
  return (
    <ImageGroupContent
      key={JSON.stringify([
        props.identity ?? props.items[0]?.target ?? null,
        props.enabled,
      ])}
      {...props}
    />
  );
}

function ImageGroupContent({
  items,
  slots: givenSlots,
  enabled,
  load,
  loadThumbnail,
  describe,
  thumbnail,
  onOpen,
}: Parameters<typeof ReplyImageGroup>[0]) {
  const root = useRef<HTMLDivElement>(null);
  const [viewerRail, setViewerRail] = useState<HTMLDivElement | null>(null);
  const opener = useRef<HTMLButtonElement>(null);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  // The read of the selected picture as it was selected.
  const [viewed, setViewed] = useState<string | null>(null);
  const [expanded, setExpanded] = useState(false);
  // What each read gave, by the read.
  const [previews, setPreviews] = useState<ReadonlyMap<string, Picture>>(
    () => new Map(),
  );
  const [decoded, setDecoded] = useState<Record<string, DecodedPicture>>({});
  const [attempts, setAttempts] = useState<Record<string, number>>({});
  const publish = useCallback((key: string, value?: Picture) => {
    setPreviews((previous) => {
      if (previous.get(key) === value) return previous;
      const next = new Map(previous);
      if (value) next.set(key, value);
      else next.delete(key);
      return next;
    });
  }, []);
  const ids = items.map((item) => JSON.stringify(item.target));
  const requests = items.map((item, index) =>
    imageRequest(item, attempts[ids[index]] ?? 0),
  );
  // The picture of a tile's earlier content, which stays until the new one is
  // decoded or has failed.
  const held = requests.map((request, index) => {
    const last = decoded[ids[index]]?.request;
    if (!last || last === request || !previews.get(last)?.image) return;
    const next = previews.get(request);
    return !next || next.image ? last : undefined;
  });
  const letGo = useRef<(request: string) => boolean>(() => false);
  letGo.current = (request) => {
    const last = held[requests.indexOf(request)];
    if (!last) return false;
    publish(last);
    previews.get(last)?.release?.();
    return true;
  };
  const makeRoom = useCallback((request: string) => letGo.current(request), []);
  const grid = !thumbnail;
  const slots = givenSlots ?? itemSlots(ids);
  const layout = slots.map((slot) => slot.key).join("\n");
  const selected = selectedId ? Math.max(0, ids.indexOf(selectedId)) : 0;
  const id = ids[selected];
  const item = items[selected];
  function select(index: number) {
    setSelectedId(ids[index]);
    setViewed(requests[index]);
  }
  const menu =
    item &&
    menuFile(item.target, item.displayPath, { openable: item.openable });
  // Only the viewer steps through a group; in the reply it is a grid.
  const choices = () =>
    items.length > 1 ? (
      <MediaChoices
        disabled={!enabled}
        onRailChange={setViewerRail}
        items={items}
        selected={selected}
        render={(_, index) => {
          const request = held[index] ?? requests[index];
          const image = previews.get(request)?.image;
          return image ? (
            <PreviewImageView key={request} image={image} alt="" />
          ) : null;
        }}
        select={select}
      />
    ) : null;
  // The viewer opens on the picture its tile has, but never on one of other
  // content than the original it is about to read.
  const shown =
    viewed === requests[selected] ? previews.get(viewed) : undefined;
  const standIn =
    shown?.image && shown.source
      ? {
          image: shown.image,
          original: shown.source,
          size: deliveredSize(shown.source),
        }
      : undefined;
  function figure(index: number) {
    const picture = items[index];
    const key = ids[index];
    const request = held[index] ?? requests[index];
    const preview = previews.get(request);
    const image = preview?.image;
    // Only a row of the side panel sizes its picture; a tile is a square.
    const known =
      image && decoded[key]?.request === request ? decoded[key] : undefined;
    const size = thumbnail ? (known ?? picture.size ?? image) : undefined;
    if (
      preview &&
      previewNotInline(preview) &&
      (!expanded || index !== selected)
    )
      return (
        <DescribedFileCard
          {...picture}
          describe={describe}
          reason={preview.reason === "capacity" ? undefined : preview.reason}
        />
      );
    return (
      <ImageFigure
        opener={index === selected ? opener : undefined}
        item={picture}
        decoded={!!known}
        style={size ? thumbnailBox(size) : undefined}
        onDecoded={(value) =>
          setDecoded((previous) => ({ ...previous, [key]: value }))
        }
        enabled={enabled}
        request={request}
        preview={preview}
        next={
          held[index]
            ? {
                request: requests[index],
                image: previews.get(requests[index])?.image,
              }
            : undefined
        }
        readOriginal={
          load &&
          ((signal) =>
            load(picture.target, { signal, priority: "interactive" }))
        }
        onOpen={
          !thumbnail && load
            ? () => {
                select(index);
                setExpanded(true);
              }
            : onOpen
        }
        onFailure={(failed) => {
          previews.get(failed)?.release?.();
          publish(failed, failure);
        }}
        onRetry={() =>
          setAttempts((prev) => ({ ...prev, [key]: (prev[key] ?? 0) + 1 }))
        }
      />
    );
  }
  return (
    <FileMenuScope className="reply-media" resetKey={id ?? layout}>
      <div
        ref={root}
        className={grid ? "reply-image-group reply-media-grid" : undefined}
        onKeyDown={grid ? navigateMedia : undefined}
      >
        {enabled &&
          requests.flatMap((request, index) =>
            [held[index], request].map(
              (id) =>
                id && (
                  <ImageRequest
                    key={id}
                    id={id}
                    load={loadThumbnail}
                    root={root}
                    viewerRail={viewerRail}
                    index={index}
                    grid={grid}
                    layout={layout}
                    publish={publish}
                    makeRoom={makeRoom}
                  />
                ),
            ),
          )}
        {grid
          ? slots.map((slot) =>
              "item" in slot ? (
                <div
                  className="reply-media-tile"
                  key={slot.key}
                  data-media-item={slot.item}
                >
                  {figure(slot.item)}
                </div>
              ) : (
                <div className="reply-media-tile" key={slot.key}>
                  <MediaStatusTile kind="image" call={slot.call} />
                </div>
              ),
            )
          : item && figure(selected)}
      </div>
      {expanded && <span hidden data-media-in-use="" />}
      {expanded && item && menu && (
        <MediaLightbox
          target={{ media: item.target, name: fileName(item.displayPath) }}
          load={load}
          standIn={standIn}
          file={menu}
          finalFocus={opener}
          animateFromTrigger
          navigation={choices()}
          onClose={() => setExpanded(false)}
        />
      )}
    </FileMenuScope>
  );
}

function ImageFigure({
  opener,
  request,
  preview,
  next,
  item,
  enabled,
  readOriginal,
  onOpen,
  style,
  decoded,
  onDecoded,
  onFailure,
  onRetry,
}: {
  opener?: RefObject<HTMLButtonElement | null>;
  /** The read whose picture is shown. */
  request: string;
  preview?: Picture;
  /** The read of newer content, decoded out of sight before it is shown. */
  next?: { request: string; image?: Picture["image"] };
  item: ReplyImageItem;
  enabled: boolean;
  /** Reads the original through the viewer tier, for a copy of it. */
  readOriginal?: (signal: AbortSignal) => Promise<FilePreview>;
  onOpen?: ImageProps["onOpen"];
  style?: CSSProperties;
  decoded: boolean;
  onDecoded: (picture: DecodedPicture) => void;
  onFailure: (request: string) => void;
  onRetry: () => void;
}) {
  const { t } = useI18n();
  const { target, displayPath, openable } = item;
  const image = preview?.image;
  // The picture is the Host's reduced image: a copy is of the original.
  const trigger = useFileMenuTrigger({
    ...menuFile(target, displayPath, { openable }),
    ...originalImageCopy(readOriginal, decoded, preview?.source),
  });
  const state =
    image || preview?.state === "ready" ? undefined : preview?.state;
  const message = !enabled
    ? "file_preview.state.error"
    : preview?.reason
      ? (`file_preview.state.${preview.reason}` as const)
      : state && (`file_preview.state.${state}` as const);
  const content = image ? (
    // The next one keeps its element as it takes the place of the first.
    [{ request, image }, next].map(
      (picture) =>
        picture?.image && (
          <PreviewImageView
            key={picture.request}
            image={picture.image}
            alt={displayPath}
            hidden={picture.request !== request}
            onReady={(width, height) =>
              onDecoded({ request: picture.request, width, height })
            }
            onFailure={() => onFailure(picture.request)}
          />
        ),
    )
  ) : (
    // Loading keeps the box but shows no text: only screen readers hear it.
    <span
      className="reply-image-placeholder"
      aria-live="polite"
      aria-busy={!message || undefined}
    >
      {message ? (
        t(message)
      ) : (
        <span className="sr-only">{t("file_preview.loading")}</span>
      )}
    </span>
  );
  return (
    <figure className="reply-image">
      {onOpen && enabled ? (
        <button
          ref={opener}
          type="button"
          className="reply-image-open focus-ring"
          style={style}
          aria-label={t("file_preview.open", { path: displayPath })}
          onClick={(event) => onOpen(event.currentTarget)}
          {...trigger}
        >
          {content}
        </button>
      ) : (
        <div
          role="group"
          tabIndex={0}
          className="reply-image-open focus-ring"
          style={style}
          aria-label={displayPath}
          {...trigger}
        >
          {content}
        </div>
      )}
      {(state === "error" || state === "changing") && (
        <button
          type="button"
          className="reply-image-retry focus-ring"
          onClick={onRetry}
        >
          {t("file_preview.retry")}
        </button>
      )}
    </figure>
  );
}
