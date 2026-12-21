import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type RefObject,
} from "react";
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
import { originalImageCopy } from "../../components/preview-image-copy.ts";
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

import {
  navigateMedia,
  revealMedia,
  stripLayout,
  type MediaSize,
} from "./media-strip.ts";
type DecodedPicture = MediaSize & { id: string };

export type ReplyImageItem = {
  target: FileTarget;
  displayPath: string;
  size?: MediaSize;
  openable?: boolean;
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

const pendingSize = { width: 480, height: 320 };
const imageBounds = {
  /** A row of the side panel's list. */
  thumbnail: { width: 48, height: 36 },
  /** A picture alone in a reply; several share a strip. */
  reply: { width: 480, height: 360 },
};

function imageBox(size: MediaSize, bounds: MediaSize): CSSProperties {
  // The strip fits each picture to a common height in CSS using the
  // conversation width. Keep the intrinsic width as the upper bound.
  const scale = Math.min(
    1,
    bounds.width / size.width,
    bounds.height / size.height,
  );
  return {
    width: `${Math.max(1, Math.round(size.width * scale))}px`,
    aspectRatio: `${size.width} / ${size.height}`,
    "--reply-image-ratio": size.width / size.height,
  } as CSSProperties;
}

const failure: Picture = {
  state: "error",
  content: "",
  truncated: false,
  redacted: false,
};

// The inline picture and the viewer's thumbnail share one prefetch lease of
// the Host's reduced image.
function ImageRequest({
  id,
  load,
  root,
  viewerRail,
  index,
  strip,
  publish,
}: {
  id: string;
  load?: FileThumbnailLoader;
  root: RefObject<HTMLDivElement | null>;
  viewerRail: HTMLDivElement | null;
  index: number;
  strip: boolean;
  publish: (key: string, value?: Picture) => void;
}) {
  const [visible, setVisible] = useState(
    typeof IntersectionObserver === "undefined",
  );
  const asCard = useRef(false);
  useEffect(() => {
    if (typeof IntersectionObserver === "undefined") return;
    const node = strip ? root.current?.children[index] : root.current;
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
      { rootMargin: strip ? "240px 0px" : "240px" },
    );
    observer.observe(node);
    const choice = viewerRail?.children[index];
    if (strip && choice) observer.observe(choice);
    return () => observer.disconnect();
  }, [index, root, viewerRail, strip]);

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
    void load(JSON.parse(id) as FileTarget, {
      signal,
      priority: "prefetch",
    }).then(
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
  }, [visible, id, load, publish]);
  return null;
}

export function ReplyImage({
  target,
  displayPath,
  size,
  openable,
  ...options
}: ImageProps) {
  return (
    <ReplyImageGroup
      items={[{ target, displayPath, size, openable }]}
      {...options}
    />
  );
}

/**
 * The images of a reply, whatever made them: one alone is a picture within
 * 480 × 360, several share a strip. The viewer steps through all of them.
 */
export function ReplyImageGroup(
  props: ImageOptions & {
    items: ReplyImageItem[];
    /** One row of the side panel's list, which opens a tab instead. */
    thumbnail?: boolean;
    onOpen?: ImageProps["onOpen"];
  },
) {
  if (!props.items.length) return null;
  return (
    <ImageGroupContent
      key={JSON.stringify([props.items[0].target, props.enabled])}
      {...props}
    />
  );
}

function ImageGroupContent({
  items,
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
  const [expanded, setExpanded] = useState(false);
  const [previews, setPreviews] = useState<ReadonlyMap<string, Picture>>(
    () => new Map(),
  );
  // Sizes outlive the preview lease so horizontal scrolling never collapses a released tile.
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
  const strip = !thumbnail && items.length > 1;
  const bounds = thumbnail ? imageBounds.thumbnail : imageBounds.reply;
  function pictureSize(key: string, index: number) {
    const image = previews.get(key)?.image;
    const known = decoded[key];
    if (known && (known.id === image?.id || (strip && !image))) return known;
    return items[index].size ?? image;
  }
  const sizes = strip
    ? ids.map((key, index) => pictureSize(key, index) ?? pendingSize)
    : [];
  const selected = selectedId ? Math.max(0, ids.indexOf(selectedId)) : 0;
  const id = ids[selected];
  const item = items[selected];
  const { target, displayPath, openable } = item;
  const menu = menuFile(target, displayPath, { openable });
  useLayoutEffect(() => {
    if (!strip || !expanded || !root.current || !opener.current) return;
    revealMedia(root.current, opener.current);
  }, [strip, expanded, id, previews, decoded]);
  // Only the viewer steps through a group; in the reply it is a strip.
  const choices = () =>
    items.length > 1 ? (
      <MediaChoices
        disabled={!enabled}
        onRailChange={setViewerRail}
        items={items}
        selected={selected}
        render={(id) => {
          const image = previews.get(id)?.image;
          return image ? <PreviewImageView image={image} alt="" /> : null;
        }}
        select={(index) => setSelectedId(ids[index])}
      />
    ) : null;
  function figure(index: number) {
    const picture = items[index];
    const key = ids[index];
    const preview = previews.get(key);
    const size = sizes[index] ?? pictureSize(key, index);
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
        decoded={!!preview?.image && decoded[key]?.id === preview.image.id}
        style={size && imageBox(size, strip ? size : bounds)}
        onDecoded={(value) =>
          setDecoded((previous) => ({ ...previous, [key]: value }))
        }
        enabled={enabled}
        preview={preview}
        readOriginal={
          load &&
          ((signal) =>
            load(picture.target, { signal, priority: "interactive" }))
        }
        onOpen={
          !thumbnail && load
            ? () => {
                setSelectedId(key);
                setExpanded(true);
              }
            : onOpen
        }
        onFailure={() => {
          preview?.release?.();
          publish(key, failure);
        }}
        onRetry={() =>
          setAttempts((prev) => ({ ...prev, [key]: (prev[key] ?? 0) + 1 }))
        }
      />
    );
  }
  return (
    <FileMenuScope className="reply-media" resetKey={id}>
      <div
        ref={root}
        className={
          strip
            ? "reply-image-group reply-image-strip reply-media-strip"
            : undefined
        }
        onKeyDown={strip ? navigateMedia : undefined}
        style={strip ? stripLayout(sizes) : undefined}
      >
        {enabled &&
          ids.map((key, index) => (
            <ImageRequest
              key={key + ":" + (attempts[key] ?? 0)}
              id={key}
              load={loadThumbnail}
              root={root}
              viewerRail={viewerRail}
              index={index}
              strip={strip}
              publish={publish}
            />
          ))}
        {strip
          ? ids.map((key, index) => (
              <div className="reply-media-tile" key={key}>
                {figure(index)}
              </div>
            ))
          : figure(selected)}
      </div>
      {expanded && (
        <MediaLightbox
          target={{ media: target, name: fileName(displayPath) }}
          load={load}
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
  preview,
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
  preview?: Picture;
  item: ReplyImageItem;
  enabled: boolean;
  /** Reads the original through the viewer tier, for a copy of it. */
  readOriginal?: (signal: AbortSignal) => Promise<FilePreview>;
  onOpen?: ImageProps["onOpen"];
  style?: CSSProperties;
  decoded: boolean;
  onDecoded: (picture: DecodedPicture) => void;
  onFailure: () => void;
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
    <PreviewImageView
      image={image}
      alt={displayPath}
      onReady={(width, height) => onDecoded({ id: image.id, width, height })}
      onFailure={onFailure}
    />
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
