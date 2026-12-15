import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { Dialog } from "./ui/dialog.tsx";
import { Icon } from "./ui/Icon.tsx";
import { useI18n } from "../i18n/context.ts";
import {
  PreviewImageView,
  type PreviewImageResource,
} from "./PreviewImageView.tsx";
import { useEventCallback } from "./ui/useEventCallback.ts";

type Props = {
  name: string;
  image?: PreviewImageResource;
  onFailure?: () => void;
  children?: ReactNode;
  fileActions?: ReactNode;
  finalFocus?: React.RefObject<HTMLElement | null>;
};

type Size = { width: number; height: number };
type Point = { x: number; y: number };
type View = Point & { scale: number | null };
const fitView: View = { scale: null, x: 0, y: 0 };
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
export function ImageLightboxPopup(props: Props) {
  return (
    <Dialog.Portal>
      <Dialog.Backdrop className="bg-[#0c0d0f]/98" />
      <ImageLightboxContent {...props} />
    </Dialog.Portal>
  );
}

function ImageLightboxContent({
  name,
  image,
  onFailure,
  children,
  fileActions,
  finalFocus,
}: Props) {
  const { t } = useI18n();
  const stage = useRef<HTMLDivElement>(null);
  const close = useRef<HTMLButtonElement>(null);
  const [viewport, setViewport] = useState<Size>({ width: 0, height: 0 });
  const [natural, setNatural] = useState<Size | null>(null);
  const [view, setView] = useState(fitView);
  const drag = useRef<(Point & { id: number }) | null>(null);
  const blankPress = useRef<(Point & { id: number }) | null>(null);
  useLayoutEffect(() => {
    setNatural(null);
    setView(fitView);
    drag.current = null;
  }, [image]);
  useLayoutEffect(() => {
    const element = stage.current!;
    function measure() {
      const { width, height } = element.getBoundingClientRect();
      setViewport({ width, height });
    }
    measure();
    window.addEventListener("resize", measure);
    return () => window.removeEventListener("resize", measure);
  }, []);

  const fit =
    natural && viewport.width && viewport.height
      ? Math.min(
          1,
          viewport.width / natural.width,
          viewport.height / natural.height,
        )
      : 1;
  const minScale = Math.min(fit, 0.1);
  const scale = view.scale ?? fit;
  const width = (natural?.width ?? 0) * scale;
  const height = (natural?.height ?? 0) * scale;
  const limitX = panLimit(width, viewport.width);
  const limitY = panLimit(height, viewport.height);
  const pannable = scale > fit;
  const x = clamp(view.x, -limitX, limitX);
  const y = clamp(view.y, -limitY, limitY);

  function zoom(multiplier: number, anchor: Point = { x: 0, y: 0 }) {
    if (!natural) return;
    setView((previous) => {
      const before = previous.scale ?? fit;
      const after = clamp(before * multiplier, minScale, maxScale);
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
    setView(view.scale === null ? { scale: 1, x: 0, y: 0 } : fitView);
  }
  const wheel = useEventCallback((event: WheelEvent) => {
    event.preventDefault();
    if (!natural || !event.deltaY) return;
    const bounds = stage.current!.getBoundingClientRect();
    zoom(event.deltaY < 0 ? step : 1 / step, {
      x: event.clientX - bounds.left - bounds.width / 2,
      y: event.clientY - bounds.top - bounds.height / 2,
    });
  });
  useLayoutEffect(() => {
    const element = stage.current!;
    element.addEventListener("wheel", wheel, { passive: false });
    return () => element.removeEventListener("wheel", wheel);
  }, [wheel]);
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
        if (!natural || event.metaKey || event.ctrlKey || event.altKey) return;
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
        {image ? (
          <div
            className="media-lightbox-image"
            data-pannable={pannable}
            style={
              natural
                ? { width, height, transform: `translate(${x}px, ${y}px)` }
                : undefined
            }
            onDoubleClick={() => natural && toggleFit()}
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
            <PreviewImageView
              image={image}
              alt={name}
              onReady={(width, height) => setNatural({ width, height })}
              onFailure={() => {
                setNatural(null);
                onFailure?.();
              }}
            />
          </div>
        ) : (
          children
        )}
      </div>
      <Dialog.Close
        ref={close}
        className="media-lightbox-close"
        aria-label={t("attachment.close_preview")}
        title={t("attachment.close_preview")}
      >
        <Icon name="close" />
      </Dialog.Close>
      {natural && (
        <div
          className="media-lightbox-toolbar"
          role="group"
          aria-label={t("image_view.controls")}
        >
          <button
            type="button"
            aria-label={t("image_view.zoom_out")}
            title={t("image_view.zoom_out")}
            disabled={scale <= minScale}
            onClick={() => zoom(1 / step)}
          >
            <Icon name="minimize" />
          </button>
          <output>{Math.round(scale * 100)}%</output>
          <button
            type="button"
            aria-label={t("image_view.zoom_in")}
            title={t("image_view.zoom_in")}
            disabled={scale >= maxScale}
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
