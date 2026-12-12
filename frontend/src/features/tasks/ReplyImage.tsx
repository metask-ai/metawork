import { useEffect, useRef, useState, type CSSProperties } from "react";
import type { FilePreview, FileTarget } from "../../contracts/contracts.ts";
import {
  FileMenuScope,
  useFileMenuTrigger,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { previewImageCopy } from "../../components/preview-image-copy.ts";
import { PreviewImageView } from "../../components/PreviewImageView.tsx";
import { useI18n } from "../../i18n/context.ts";
import { MediaLightbox } from "../../components/MediaLightbox.tsx";
import { useEventCallback } from "../../components/ui/useEventCallback.ts";
import { fileName } from "./FileCard.tsx";
import { DescribedFileCard } from "./DescribedFileCard.tsx";
import {
  menuFile,
  previewNotInline,
  type FileDescriber,
  type FilePreviewLoader,
} from "./reply-files.ts";

const maxWidth = 288;
const maxHeight = 180;

/** The box an image of this size is shown in, so nothing moves when it loads. */
function imageBox(
  size: { width: number; height: number },
  thumbnail = false,
): CSSProperties {
  const scale = Math.min(
    1,
    (thumbnail ? 48 : maxWidth) / size.width,
    (thumbnail ? 36 : maxHeight) / size.height,
  );
  return {
    width: `${Math.max(1, Math.round(size.width * scale))}px`,
    aspectRatio: `${size.width} / ${size.height}`,
  };
}

/** An image of the reply: one the Host generated, or one that was delivered. */
export function ReplyImage(props: {
  target: FileTarget;
  displayPath: string;
  /** Known before it loads, for an image that was described first. */
  size?: { width: number; height: number };
  openable?: boolean;
  enabled: boolean;
  load?: FilePreviewLoader;
  describe?: FileDescriber;
  onOpen?: (opener: HTMLButtonElement) => void;
  thumbnail?: boolean;
}) {
  return (
    <FileMenuScope
      className="reply-media"
      resetKey={JSON.stringify(props.target)}
    >
      <ReplyImageContent
        key={JSON.stringify([
          props.target,
          props.enabled,
          Boolean(props.onOpen),
        ])}
        {...props}
      />
    </FileMenuScope>
  );
}

function ReplyImageContent({
  target,
  displayPath,
  size,
  openable,
  enabled,
  load,
  describe,
  onOpen,
  thumbnail,
}: Parameters<typeof ReplyImage>[0]) {
  const root = useRef<HTMLElement | null>(null);
  const opener = useRef<HTMLButtonElement>(null);
  const [expanded, setExpanded] = useState(false);
  const identity = JSON.stringify(target);
  const [result, setResult] = useState<{
    identity: string;
    value: FilePreview;
  } | null>(null);
  const [attempt, setAttempt] = useState(0);
  // What is not shown in place stays a card: asking again each time it comes
  // into view would move everything below it.
  const [notInline, setNotInline] = useState<string | null>(null);
  const asCard = notInline === identity;
  const preview =
    enabled && result?.identity === identity ? result.value : null;
  const menu = menuFile(target, displayPath, { openable });

  useEffect(() => {
    let current = true;
    let owned: FilePreview | undefined;
    let controller = new AbortController();
    let version = 0;
    setResult(null);
    if (!enabled || !load || asCard) return;
    let started = false;
    function request() {
      if (started) return;
      started = true;
      controller = new AbortController();
      const requestVersion = ++version;
      void load!(JSON.parse(identity) as FileTarget, {
        signal: controller.signal,
        priority: "prefetch",
      }).then(
        (value) => {
          if (!current || requestVersion !== version) {
            value.release?.();
          } else if (previewNotInline(value)) {
            value.release?.();
            setNotInline(identity);
          } else {
            owned = value;
            setResult({ identity, value });
          }
        },
        () => {
          if (current && requestVersion === version)
            setResult({
              identity,
              value: {
                state: "error",
                content: "",
                truncated: false,
                redacted: false,
              },
            });
        },
      );
    }
    const observer =
      typeof IntersectionObserver === "undefined"
        ? null
        : new IntersectionObserver(
            (entries) => {
              if (entries.some((entry) => entry.isIntersecting)) {
                request();
              } else if (started) {
                version++;
                controller.abort();
                owned?.release?.();
                owned = undefined;
                started = false;
                setResult(null);
              }
            },
            { rootMargin: "240px" },
          );
    if (observer && root.current) observer.observe(root.current);
    else request();
    return () => {
      current = false;
      controller.abort();
      owned?.release?.();
      observer?.disconnect();
    };
  }, [identity, enabled, load, attempt, asCard]);

  if (asCard && !expanded)
    return (
      <DescribedFileCard
        target={target}
        displayPath={displayPath}
        openable={openable}
        describe={describe}
      />
    );
  return (
    <>
      <ImageFigure
        onEnlarge={(button) => {
          opener.current = button;
          setExpanded(true);
        }}
        root={root}
        preview={preview}
        displayPath={displayPath}
        menu={menu}
        size={size}
        enabled={enabled}
        onOpen={onOpen}
        thumbnail={thumbnail}
        onFailure={() => {
          preview?.release?.();
          setResult({
            identity,
            value: {
              state: "error",
              content: "",
              truncated: false,
              redacted: false,
            },
          });
        }}
        onRetry={() => setAttempt((value) => value + 1)}
      />
      {expanded && (
        <MediaLightbox
          target={{ media: target, name: fileName(displayPath) }}
          load={load}
          file={menu}
          finalFocus={opener}
          onClose={() => setExpanded(false)}
        />
      )}
    </>
  );
}

function ImageFigure({
  onEnlarge,
  root,
  preview,
  displayPath,
  menu,
  size,
  enabled,
  onOpen,
  thumbnail,
  onFailure,
  onRetry,
}: {
  onEnlarge: (opener: HTMLButtonElement) => void;
  root: React.RefObject<HTMLElement | null>;
  preview: FilePreview | null;
  displayPath: string;
  menu: MenuFile;
  size?: { width: number; height: number };
  enabled: boolean;
  onOpen?: (opener: HTMLButtonElement) => void;
  thumbnail?: boolean;
  onFailure: () => void;
  onRetry: () => void;
}) {
  const { t } = useI18n();
  const cancelClick = useRef<() => void>(() => {});
  const openPanel = useEventCallback(onOpen);
  useEffect(() => () => cancelClick.current(), []);

  function handleClick(event: React.MouseEvent<HTMLButtonElement>) {
    cancelClick.current();
    const button = event.currentTarget;
    if (event.detail === 0) {
      openPanel?.(button);
      return;
    }
    if (event.detail === 2) {
      onEnlarge(button);
      return;
    }
    if (event.detail !== 1) return;

    const { clientX, clientY } = event;
    const columns = button.closest(".app-columns");
    function afterReflow(second: MouseEvent) {
      if (
        second.detail !== 2 ||
        !(second.target instanceof Node) ||
        !columns?.contains(second.target) ||
        button.contains(second.target) ||
        Math.hypot(second.clientX - clientX, second.clientY - clientY) > 5
      )
        return;
      second.preventDefault();
      second.stopPropagation();
      onEnlarge(button);
    }
    const timer = setTimeout(() => {
      // A slow system double-click can land outside the thumbnail once this
      // single click opens the panel. Only its next click can complete it.
      if (button.closest('.app-window[data-right-panel-open="false"]'))
        document.addEventListener("click", afterReflow, {
          capture: true,
          once: true,
        });
      openPanel?.(button);
    }, 300);
    cancelClick.current = () => {
      clearTimeout(timer);
      document.removeEventListener("click", afterReflow, true);
    };
  }
  // A rotated photograph is only known to be one once it is decoded.
  const [decoded, setDecoded] = useState<{
    id: string;
    width: number;
    height: number;
  } | null>(null);
  const image = preview?.image;
  const trigger = useFileMenuTrigger({
    ...menu,
    copyImage: previewImageCopy(image, decoded?.id === image?.id),
  });
  const state =
    image || preview?.state === "ready" ? undefined : preview?.state;
  const natural = image && decoded?.id === image.id ? decoded : (size ?? image);
  const content = image ? (
    <PreviewImageView
      image={image}
      alt={displayPath}
      onReady={(width, height) => setDecoded({ id: image.id, width, height })}
      onFailure={onFailure}
    />
  ) : (
    <span className="reply-image-placeholder" aria-live="polite">
      {!enabled
        ? t("file_preview.state.error")
        : preview?.reason
          ? t(`file_preview.state.${preview.reason}`)
          : state
            ? t(`file_preview.state.${state}`)
            : t("file_preview.loading")}
    </span>
  );
  return (
    <figure ref={root} className="reply-image">
      {onOpen && enabled ? (
        <button
          type="button"
          className="reply-image-open focus-ring"
          style={natural && imageBox(natural, thumbnail)}
          aria-label={t("file_preview.open", { path: displayPath })}
          onClick={handleClick}
          {...trigger}
        >
          {content}
        </button>
      ) : (
        <div
          role="group"
          tabIndex={0}
          className="reply-image-open focus-ring"
          style={natural && imageBox(natural, thumbnail)}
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
