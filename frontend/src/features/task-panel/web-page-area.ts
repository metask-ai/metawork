import type { WebPageStage } from "./web-pages.ts";

/** What the element for a page looks like at one moment. */
export type AreaView = {
  rect: { left: number; top: number; right: number; bottom: number } | null;
  /** A column or the file tree is being resized with the pointer. */
  resizing: boolean;
  /** An animation moves the element or changes its size. */
  moving: boolean;
  /** A menu or dialog is open, wherever it is. */
  popup: boolean;
  /** Something of the interface lies over the element. */
  overlapped: boolean;
  /** The panel is closing, or a page of its own lies over the window. */
  inert: boolean;
  scale: number;
};

/**
 * Where a page stands, and whether it has to make way. A native page is
 * always above the interface, so this one function decides when it is
 * hidden: under anything that lies over it, while a column is dragged and
 * while the panel moves. An open menu or dialog hides it even beside it,
 * because a press on the page would not reach the interface to close it.
 * While the window itself is resized the page follows instead.
 */
export function webPageStage(
  view: AreaView,
  windowResizing: boolean,
): WebPageStage | null {
  const { rect, scale } = view;
  if (!rect) return null;
  // Whole device pixels, so the page meets the interface without a seam.
  const snap = (value: number) => Math.round(value * scale) / scale;
  const x = Math.max(0, snap(rect.left));
  const y = Math.max(0, snap(rect.top));
  const width = snap(rect.right) - x;
  const height = snap(rect.bottom) - y;
  if (width < 1 || height < 1) return null;
  return {
    bounds: { x, y, width, height, scale },
    covered:
      view.resizing ||
      view.popup ||
      view.overlapped ||
      view.inert ||
      (view.moving && !windowResizing),
  };
}

const resizingSelector =
  '.app-window[data-resizing-left="true"], .app-window[data-resizing-right="true"], .task-panel-body[data-resizing-tree="true"]';
const popupSelector =
  '[role="menu"][data-open], [role="listbox"][data-open], [role="dialog"][data-open], [role="alertdialog"][data-open]';
/** What covers the window from inside the interface's own root. */
const coverSelector = ".panel-scrim, .app-overlay-layer";
const sizeProperty = /^(?:flex-basis|flex-grow|width|height|grid-template)/;

type Rect = NonNullable<AreaView["rect"]>;

function overlaps(element: Element, area: Rect): boolean {
  const rect = element.getBoundingClientRect();
  // A portal's own container has no size; what it shows is inside.
  if (rect.width <= 0 || rect.height <= 0)
    return [...element.children].some((child) => overlaps(child, area));
  return (
    rect.left < area.right &&
    rect.right > area.left &&
    rect.top < area.bottom &&
    rect.bottom > area.top
  );
}

function moves(element: Element) {
  return (document.getAnimations?.() ?? []).some((animation) => {
    if (animation.playState !== "running") return false;
    const target = (animation.effect as KeyframeEffect | null)?.target;
    if (!target) return false;
    if (target.contains(element)) return true;
    const property = (animation as CSSTransition).transitionProperty;
    return (
      !!property &&
      sizeProperty.test(property) &&
      target.closest(".app-columns") !== null
    );
  });
}

function look(element: HTMLElement): AreaView {
  const box = element.getBoundingClientRect();
  const rect =
    box.width > 0 && box.height > 0
      ? { left: box.left, top: box.top, right: box.right, bottom: box.bottom }
      : null;
  return {
    rect,
    resizing: document.querySelector(resizingSelector) !== null,
    moving: moves(element),
    popup: document.querySelector(popupSelector) !== null,
    overlapped:
      rect !== null &&
      ([...document.body.children].some(
        (layer) => !layer.contains(element) && overlaps(layer, rect),
      ) ||
        [...document.querySelectorAll(coverSelector)].some((cover) =>
          overlaps(cover, rect),
        )),
    inert: element.closest("[inert]") !== null,
    scale: window.devicePixelRatio || 1,
  };
}

/** How long after the window's last resize its columns may still settle. */
const windowResizeMs = 400;

/**
 * Watches the element a page stands in and reports where it is and whether
 * the page has to make way, each time either changes. It looks when the
 * interface changes (a popup, a column, the window, an animation) and goes
 * on looking, frame by frame, until nothing moves any more; a page that was
 * hidden comes back only once it has stood still for a frame.
 */
export function watchWebPageArea(
  element: HTMLElement,
  report: (stage: WebPageStage | null) => void,
): () => void {
  let frame = 0;
  let still = 0;
  let resizedAt = -Infinity;
  let seen = "";
  let reported = "";
  let shown = false;

  const step = () => {
    const view = look(element);
    const stage = webPageStage(
      view,
      performance.now() - resizedAt < windowResizeMs,
    );
    const now = JSON.stringify(stage);
    still = now === seen && !view.moving ? still + 1 : 0;
    seen = now;
    const settling = !!stage && !stage.covered && !shown && still === 0;
    const next = settling ? { ...stage, covered: true } : stage;
    shown = !!next && !next.covered;
    const text = JSON.stringify(next);
    if (text !== reported) {
      reported = text;
      report(next);
    }
    if (still < 2) frame = window.requestAnimationFrame(step);
    else frame = 0;
  };
  /** Looks now, so a page makes way in the frame that covers it. */
  const wake = () => {
    window.cancelAnimationFrame(frame);
    still = 0;
    step();
  };

  const layers = new MutationObserver(wake);
  const watchLayers = () => {
    layers.disconnect();
    layers.observe(document.body, { childList: true });
    for (const layer of document.body.children)
      if (!layer.contains(element))
        layers.observe(layer, {
          attributes: true,
          attributeFilter: ["class", "data-open", "hidden", "style"],
          childList: true,
          subtree: true,
        });
  };
  const roots = new MutationObserver((records) => {
    if (records.some((record) => record.target === document.body))
      watchLayers();
    wake();
  });
  roots.observe(document.body, { childList: true });
  for (const part of [
    element.closest(".app-window"),
    element.closest(".task-panel-body"),
  ])
    if (part) roots.observe(part, { attributes: true });
  watchLayers();

  const resized = () => {
    resizedAt = performance.now();
    wake();
  };
  const animated = (event: Event) => {
    const property = (event as TransitionEvent).propertyName;
    if (property && !/^(?:transform|translate)$/.test(property))
      if (!sizeProperty.test(property)) return;
    wake();
  };
  const size =
    typeof ResizeObserver === "undefined" ? null : new ResizeObserver(wake);
  size?.observe(element);
  window.addEventListener("resize", resized);
  const animations = ["transitionrun", "transitionend", "transitioncancel"];
  for (const name of animations) document.addEventListener(name, animated);
  wake();

  return () => {
    window.cancelAnimationFrame(frame);
    layers.disconnect();
    roots.disconnect();
    size?.disconnect();
    window.removeEventListener("resize", resized);
    for (const name of animations) document.removeEventListener(name, animated);
  };
}
