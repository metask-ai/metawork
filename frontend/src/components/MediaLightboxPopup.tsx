import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { Dialog } from "./ui/dialog.tsx";
import { Icon } from "./ui/Icon.tsx";
import { useI18n } from "../i18n/context.ts";
import {
  PreviewImageView,
  type PreviewImageResource,
} from "./PreviewImageView.tsx";
import { useEventCallback } from "./ui/useEventCallback.ts";

type Size = { width: number; height: number };
/** The whole picture, smaller, shown until the image itself is decoded. */
export type StandIn = {
  image: PreviewImageResource;
  /** The size of the original it is of. */
  original: Size;
  /** The size the image will be: smaller for a fit of the original, and then
   * only as near as rounding allows. */
  size: Size;
};

type Props = {
  name: string;
  /** What is viewed. Zoom, position and the entry are this one's. */
  identity: string;
  image?: PreviewImageResource;
  standIn?: StandIn;
  video?: Size & { content: ReactNode };
  /** The image itself is shown. */
  onReady?: () => void;
  onFailure?: () => void;
  /** What is said while the picture is not there, or not all of it. */
  children?: ReactNode;
  fileActions?: ReactNode;
  navigation?: ReactNode;
  finalFocus?: React.RefObject<HTMLElement | null>;
  motion?: "open" | "close";
};

type Point = { x: number; y: number };
type View = Point & { scale: number | null };
const fitView: View = { scale: null, x: 0, y: 0 };
type Picture = {
  /** The size of the original it is of. */
  original: Size;
  /** Its size at 100%, which is kept as the image replaces its stand-in. */
  size: Size;
  /** The scale that shows the image pixel for pixel. */
  exact: number;
  view: View;
  /** The image is shown, not a stand-in. */
  settled: boolean;
};
const sameSize = (a: Size, b: Size) =>
  a.width === b.width && a.height === b.height;
const maxScale = 8;
const step = 1.25;
// How far a press on the empty stage may travel and still count as a click.
const clickSlop = 5;
const clamp = (value: number, min: number, max: number) =>
  Math.min(max, Math.max(min, value));
const moved = (from: Point, to: { clientX: number; clientY: number }) =>
  Math.hypot(to.clientX - from.x, to.clientY - from.y) > clickSlop;

function panLimit(image: number, viewport: number) {
  // Keep a reachable strip of the image inside the viewport at either edge.
  return (image + viewport) / 2 - Math.min(32, image / 2, viewport / 2);
}

/** Mounted with the portal so each opening starts fitted to the window. */
export function MediaLightboxPopup(props: Props) {
  return (
    <Dialog.Portal>
      <Dialog.Backdrop
        className="media-lightbox-backdrop bg-[#0c0d0f]/98"
        data-image-motion={props.motion}
      />
      <MediaLightboxContent {...props} />
    </Dialog.Portal>
  );
}

function MediaLightboxContent({
  name,
  identity,
  image,
  standIn,
  video,
  onReady,
  onFailure,
  children,
  fileActions,
  navigation,
  finalFocus,
  motion,
}: Props) {
  const { t } = useI18n();
  const stage = useRef<HTMLDivElement>(null);
  const frame = useRef<HTMLDivElement>(null);
  const entering = useRef<string | null>(name);
  const animation = useRef<Animation | null>(null);
  const close = useRef<HTMLButtonElement>(null);
  const [viewport, setViewport] = useState<Size>({ width: 0, height: 0 });
  const [picture, setPicture] = useState<Picture | null>(null);
  const [unusable, setUnusable] = useState<PreviewImageResource | null>(null);
  const view = picture?.view ?? fitView;
  const setView = (next: View | ((previous: View) => View)) =>
    setPicture(
      (current) =>
        current && {
          ...current,
          view: typeof next === "function" ? next(current.view) : next,
        },
    );
  const first =
    standIn && standIn.image !== unusable && !picture?.settled
      ? standIn
      : undefined;
  const pictured = !!(image || first);
  const drag = useRef<(Point & { id: number }) | null>(null);
  const blankPress = useRef<(Point & { id: number }) | null>(null);
  useLayoutEffect(() => {
    setPicture(null);
    drag.current = null;
  }, [identity]);
  useLayoutEffect(() => {
    const element = stage.current!;
    function measure() {
      const { width, height } = element.getBoundingClientRect();
      setViewport({ width, height });
    }
    measure();
    const observer =
      typeof ResizeObserver === "undefined"
        ? null
        : new ResizeObserver(measure);
    observer?.observe(element);
    window.addEventListener("resize", measure);
    return () => {
      observer?.disconnect();
      window.removeEventListener("resize", measure);
    };
  }, []);

  const size = video ?? picture?.size;
  const fit =
    size && viewport.width && viewport.height
      ? Math.min(
          video ? Infinity : 1,
          viewport.width / size.width,
          viewport.height / size.height,
        )
      : 1;
  const minScale = Math.min(fit, 0.1);
  // A fit of an original past the WebView limits has no more detail to show
  // than its own pixels: it zooms to its 1:1 and no further.
  const reduced =
    image?.original ??
    (first && !sameSize(first.size, first.original) ? first.original : null);
  const exact = picture?.exact ?? 1;
  const ceiling = reduced ? Math.max(fit, exact) : maxScale;
  const scale = view.scale ?? fit;
  const width = (size?.width ?? 0) * scale;
  const height = (size?.height ?? 0) * scale;
  const limitX = panLimit(width, viewport.width);
  const limitY = panLimit(height, viewport.height);
  const pannable = scale > fit;
  const x = clamp(view.x, -limitX, limitX);
  const y = clamp(view.y, -limitY, limitY);

  // An explicit zoom, a resize or another picture takes over immediately. The
  // image that replaces its stand-in does not: it is the same picture.
  useLayoutEffect(
    () => () => animation.current?.cancel(),
    [identity, name, view, viewport.width, viewport.height],
  );
  useLayoutEffect(() => {
    const element = frame.current;
    const trigger = finalFocus?.current;
    const closing = motion === "close";
    // A thumbnail can be selected even before the first decode finishes.
    if (name !== entering.current) entering.current = null;
    if (
      !motion ||
      (!closing && entering.current === null) ||
      !element ||
      !trigger ||
      !width ||
      !height ||
      !viewport.width ||
      !viewport.height
    )
      return;
    entering.current = null;
    if (
      !element.animate ||
      window.matchMedia?.("(prefers-reduced-motion: reduce)").matches
    )
      return;

    // The frame is centered in the stage, which may be offset by the thumbnail
    // strip. Measure again on exit because the selected picture may have changed.
    const source = trigger.getBoundingClientRect();
    const bounds = stage.current!.getBoundingClientRect();
    const ratio = Math.min(source.width / width, source.height / height);
    if (!ratio || source.bottom <= 0 || source.top >= window.innerHeight)
      return;
    const dx = source.left + source.width / 2 - bounds.left - bounds.width / 2;
    const dy = source.top + source.height / 2 - bounds.top - bounds.height / 2;
    const radius =
      parseFloat(getComputedStyle(trigger).borderTopLeftRadius) || 0;
    const thumbnail = {
      transform: `translate(${dx}px, ${dy}px) scale(${ratio})`,
      borderRadius: `${radius / ratio}px`,
    };
    // Capture the current frame before cancelling a quick, interrupted entry.
    const style = getComputedStyle(element);
    const current = {
      transform: style.transform,
      borderRadius: style.borderRadius,
    };
    animation.current?.cancel();
    animation.current = closing
      ? element.animate([current, thumbnail], {
          duration: 180,
          easing: "cubic-bezier(.32, 0, .65, 1)",
          fill: "forwards",
        })
      : element.animate([thumbnail, current], {
          duration: 250,
          easing: "cubic-bezier(.2, .8, .2, 1)",
        });
  }, [
    motion,
    name,
    finalFocus,
    width,
    height,
    viewport.width,
    viewport.height,
  ]);

  function zoom(multiplier: number, anchor: Point = { x: 0, y: 0 }) {
    const natural = picture?.size;
    if (!natural) return;
    setView((previous) => {
      const before = previous.scale ?? fit;
      // A stand-in may have been zoomed past what the image then allows.
      const after = clamp(
        before * multiplier,
        minScale,
        Math.max(ceiling, before),
      );
      // Keep the same image pixel under the pointer as its distance from
      // the center grows, while keeping the image within reach.
      function offset(
        old: number,
        cursor: number,
        size: number,
        available: number,
      ) {
        const oldLimit = panLimit(size * before, available);
        const newLimit = panLimit(size * after, available);
        const origin = clamp(old, -oldLimit, oldLimit);
        return clamp(
          cursor + ((origin - cursor) * after) / before,
          -newLimit,
          newLimit,
        );
      }
      return {
        scale: after,
        x: offset(previous.x, anchor.x, natural.width, viewport.width),
        y: offset(previous.y, anchor.y, natural.height, viewport.height),
      };
    });
  }
  function toggleFit() {
    setView(view.scale === null ? { scale: exact, x: 0, y: 0 } : fitView);
  }
  const wheel = useEventCallback((event: WheelEvent) => {
    event.preventDefault();
    if (!picture || !event.deltaY) return;
    const bounds = stage.current!.getBoundingClientRect();
    zoom(event.deltaY < 0 ? step : 1 / step, {
      x: event.clientX - bounds.left - bounds.width / 2,
      y: event.clientY - bounds.top - bounds.height / 2,
    });
  });
  useLayoutEffect(() => {
    const element = stage.current!;
    if (!pictured) return;
    element.addEventListener("wheel", wheel, { passive: false });
    return () => element.removeEventListener("wheel", wheel);
  }, [pictured, wheel]);
  const toggleLabel = t(
    view.scale === null ? "image_view.actual_size" : "image_view.fit",
  );
  // The empty stage, or the narrow margin around it: no image, state message
  // or control.
  const blank = (event: React.SyntheticEvent) =>
    event.target === event.currentTarget || event.target === stage.current;
  return (
    <Dialog.Popup
      fullscreen
      className="media-lightbox scheme-dark text-[#fafafa]"
      data-image-motion={motion}
      initialFocus={close}
      finalFocus={finalFocus}
      // A click on the empty area closes the viewer. The press and the
      // release must both land there with no drag in between: a press on the
      // image released here still makes the browser click the stage.
      onPointerDown={(event) => {
        blankPress.current =
          event.button === 0 && blank(event)
            ? { id: event.pointerId, x: event.clientX, y: event.clientY }
            : null;
      }}
      onPointerMove={(event) => {
        const press = blankPress.current;
        if (press?.id === event.pointerId && moved(press, event))
          blankPress.current = null;
      }}
      onPointerUp={(event) => {
        if (blankPress.current?.id === event.pointerId && !blank(event))
          blankPress.current = null;
      }}
      onPointerCancel={() => {
        blankPress.current = null;
      }}
      onClick={(event) => {
        const press = blankPress.current;
        blankPress.current = null;
        // Through the close button, so the dialog closes for the same reason,
        // through the same onOpenChange and focus return, as pressing it.
        if (press && blank(event) && !moved(press, event))
          close.current?.click();
      }}
      onKeyDown={(event) => {
        if (!picture || event.metaKey || event.ctrlKey || event.altKey) return;
        switch (event.key) {
          case "+":
          case "=":
            zoom(step);
            break;
          case "-":
            zoom(1 / step);
            break;
          case "0":
            setView(fitView);
            break;
          default:
            return;
        }
        event.preventDefault();
        event.stopPropagation();
      }}
    >
      <Dialog.Title className="sr-only" dir="auto">
        {name}
      </Dialog.Title>
      <div ref={stage} className="media-lightbox-stage">
        {video ? (
          <div
            ref={frame}
            className="media-lightbox-video"
            style={{ width, height }}
          >
            {video.content}
          </div>
        ) : pictured ? (
          <div
            ref={frame}
            className="media-lightbox-image"
            data-pannable={pannable}
            style={
              picture
                ? { width, height, transform: `translate(${x}px, ${y}px)` }
                : undefined
            }
            onDoubleClick={() => picture && toggleFit()}
            onDragStart={(event) => event.preventDefault()}
            onPointerDown={(event) => {
              if (event.button !== 0 || drag.current || !pannable) return;
              drag.current = {
                id: event.pointerId,
                x: event.clientX - x,
                y: event.clientY - y,
              };
              event.currentTarget.setPointerCapture(event.pointerId);
            }}
            onPointerMove={(event) => {
              const start = drag.current;
              if (!start || start.id !== event.pointerId) return;
              setView({
                scale,
                x: clamp(event.clientX - start.x, -limitX, limitX),
                y: clamp(event.clientY - start.y, -limitY, limitY),
              });
            }}
            onPointerUp={(event) => {
              if (drag.current?.id === event.pointerId) drag.current = null;
            }}
            onLostPointerCapture={() => {
              drag.current = null;
            }}
          >
            {first && (
              <span className="media-lightbox-stand-in">
                <PreviewImageView
                  image={first.image}
                  alt={name}
                  onReady={() =>
                    setPicture(
                      (current) =>
                        current ?? {
                          original: first.original,
                          size: first.size,
                          exact: 1,
                          view: fitView,
                          settled: false,
                        },
                    )
                  }
                  onFailure={() => setUnusable(first.image)}
                />
              </span>
            )}
            {image && (
              <PreviewImageView
                image={image}
                alt={name}
                hidden={!!first}
                onReady={(width, height) => {
                  const own = { width, height };
                  const original = image.original ?? own;
                  setPicture((current) =>
                    current && sameSize(current.original, original)
                      ? {
                          ...current,
                          exact: width / current.size.width,
                          settled: true,
                        }
                      : {
                          original,
                          size: own,
                          exact: 1,
                          view: fitView,
                          settled: true,
                        },
                  );
                  onReady?.();
                }}
                onFailure={() => {
                  setPicture(null);
                  onFailure?.();
                }}
              />
            )}
          </div>
        ) : null}
        {children}
      </div>
      <Dialog.Close
        ref={close}
        className="media-lightbox-close"
        aria-label={t("attachment.close_preview")}
        title={t("attachment.close_preview")}
      >
        <Icon name="close" />
      </Dialog.Close>
      {navigation && (
        <div className="media-lightbox-navigation">{navigation}</div>
      )}
      {pictured && picture && (
        <div
          className="media-lightbox-toolbar"
          role="group"
          aria-label={t("image_view.controls")}
        >
          {reduced && (
            <p className="media-lightbox-caption">
              {t("file_preview.reduced", {
                width: reduced.width,
                height: reduced.height,
              })}
            </p>
          )}
          <button
            type="button"
            aria-label={t("image_view.zoom_out")}
            title={t("image_view.zoom_out")}
            disabled={scale <= minScale}
            onClick={() => zoom(1 / step)}
          >
            <Icon name="minimize" />
          </button>
          <output>{Math.round((scale / exact) * 100)}%</output>
          <button
            type="button"
            aria-label={t("image_view.zoom_in")}
            title={t("image_view.zoom_in")}
            disabled={scale >= ceiling}
            onClick={() => zoom(step)}
          >
            <Icon name="plus" />
          </button>
          <button
            type="button"
            className="media-lightbox-mode"
            aria-label={toggleLabel}
            title={toggleLabel}
            onClick={toggleFit}
          >
            {view.scale === null ? "1:1" : t("image_view.fit")}
          </button>
          {fileActions}
        </div>
      )}
    </Dialog.Popup>
  );
}
