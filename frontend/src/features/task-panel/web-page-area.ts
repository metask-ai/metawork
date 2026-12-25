import type { WebPageStage } from "./web-pages.ts";

type Rect = { left: number; top: number; right: number; bottom: number };

/** What the element for a page looks like at one moment. */
export type AreaView = {
  rect: Rect | null;
  /** A column or the file tree is being resized with the pointer. */
  resizing: boolean;
  /** An animation moves the element or changes its size. */
  moving: boolean;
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
 * while the panel moves. While the window itself is resized the page
 * follows instead.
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
      view.overlapped ||
      view.inert ||
      (view.moving && !windowResizing),
  };
}

const resizingSelector =
  '.app-window[data-resizing-left="true"], .app-window[data-resizing-right="true"], .task-panel-body[data-resizing-tree="true"]';
/** What covers the window from inside the interface's own root. */
const coverSelector = ".panel-scrim, .app-overlay-layer";
/**
 * What never makes a page hide: a hint shown on hover, and the empty
 * backdrop Base UI lays over the window only to notice a press outside a
 * menu. That one has no class, unlike every backdrop to be seen, and loses
 * its own mark while the menu closes.
 */
const passingSelector =
  '[data-hover-hint], [role="presentation"][style*="inset: 0px"]:not([class])';
const sizeProperty = /^(?:flex-basis|flex-grow|width|height|grid-template)/;
const moveProperty = /^(?:transform|translate|scale)$/;

function overlaps(element: Element, area: Rect): boolean {
  if (element.matches(passingSelector)) return false;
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

/** The animations under way that move the element or change its size. */
function moves(element: Element): Animation[] {
  return (document.getAnimations?.() ?? []).filter((animation) => {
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

function look(element: HTMLElement, moving: boolean): AreaView {
  const box = element.getBoundingClientRect();
  const rect =
    box.width > 0 && box.height > 0
      ? { left: box.left, top: box.top, right: box.right, bottom: box.bottom }
      : null;
  return {
    rect,
    resizing: document.querySelector(resizingSelector) !== null,
    moving,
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
 * the page has to make way, each time either changes. It looks when
 * something opens, closes or moves, never frame by frame while nothing
 * does; a page that was hidden comes back once it has stood still for a
 * frame. Only while the window itself is resized does it follow the columns
 * through their animation.
 */
export function watchWebPageArea(
  element: HTMLElement,
  report: (stage: WebPageStage | null) => void,
): () => void {
  let frame = 0;
  let looks = 0;
  let resizedAt = -Infinity;
  let seen = "";
  let reported = "";
  let shown = false;

  const next = () => {
    window.cancelAnimationFrame(frame);
    frame = window.requestAnimationFrame(wake);
  };
  /** Looks now, so a page makes way in the frame that covers it. */
  function wake() {
    window.cancelAnimationFrame(frame);
    const turn = ++looks;
    const animations = moves(element);
    const windowResizing = performance.now() - resizedAt < windowResizeMs;
    const stage = webPageStage(
      look(element, animations.length > 0),
      windowResizing,
    );
    const now = JSON.stringify(stage);
    const settling = !!stage && !stage.covered && !shown && now !== seen;
    seen = now;
    const told = settling ? { ...stage, covered: true } : stage;
    shown = !!told && !told.covered;
    const text = JSON.stringify(told);
    if (text !== reported) {
      reported = text;
      report(told);
    }
    if (settling || (animations.length > 0 && windowResizing)) next();
    else if (animations.length > 0)
      void Promise.allSettled(
        animations.map((animation) => animation.finished),
      ).then(() => {
        if (turn === looks) wake();
      });
  }

  const layers = new MutationObserver(wake);
  const watchLayers = () => {
    layers.disconnect();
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
    element.closest(".task-panel"),
    element.closest(".task-panel-body"),
  ])
    if (part) roots.observe(part, { attributes: true });
  watchLayers();

  const resized = () => {
    resizedAt = performance.now();
    wake();
  };
  const animated = ({ propertyName }: TransitionEvent) => {
    if (sizeProperty.test(propertyName) || moveProperty.test(propertyName))
      wake();
  };
  const size =
    typeof ResizeObserver === "undefined" ? null : new ResizeObserver(wake);
  size?.observe(element);
  window.addEventListener("resize", resized);
  const animations = [
    "transitionrun",
    "transitionend",
    "transitioncancel",
  ] as const;
  for (const name of animations) document.addEventListener(name, animated);
  wake();

  return () => {
    looks = -1;
    window.cancelAnimationFrame(frame);
    layers.disconnect();
    roots.disconnect();
    size?.disconnect();
    window.removeEventListener("resize", resized);
    for (const name of animations) document.removeEventListener(name, animated);
  };
}
