import assert from "node:assert/strict";
import test from "node:test";
import { join } from "node:path";
import { JSDOM } from "jsdom";
import { createElement, StrictMode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><body></body>", {
  pretendToBeVisual: true,
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Image: dom.window.Image,
  MutationObserver: dom.window.MutationObserver,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
let frames, nextFrame, now, reduced, fine, decoding;
let pokes;
// The dent map is drawn once per page, so these are not reset between tests.
let mapPixels = null;
let mapDraws = 0;
window.SVGElement.prototype.animate = function (keyframes, options) {
  const animation = {
    keyframes,
    options,
    cancelled: false,
    onfinish: null,
    oncancel: null,
    cancel() {
      this.cancelled = true;
      this.oncancel?.();
    },
  };
  pokes.push(animation);
  return animation;
};
const media = new Map();
window.matchMedia = (query) => {
  if (!media.has(query)) {
    const value = new window.EventTarget();
    Object.defineProperty(value, "matches", {
      get: () => (query.includes("reduced-motion") ? reduced : fine),
    });
    media.set(query, value);
  }
  return media.get(query);
};
globalThis.requestAnimationFrame = (callback) => {
  const id = ++nextFrame;
  frames.set(id, callback);
  return id;
};
globalThis.cancelAnimationFrame = (id) => frames.delete(id);
window.HTMLCanvasElement.prototype.getContext = () => ({
  createImageData: (width, height) => ({
    data: new Uint8ClampedArray(width * height * 4),
  }),
  putImageData: (image) => {
    mapPixels = image.data;
    mapDraws++;
  },
});
window.HTMLCanvasElement.prototype.toDataURL = () =>
  "data:image/png;base64,fixture";
window.HTMLImageElement.prototype.decode = () => decoding;
const { render, cleanup, act } = await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { InteractiveBrandLogo } = await vite.ssrLoadModule(
  "/src/features/tasks/InteractiveBrandLogo.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.beforeEach(() => {
  frames = new Map();
  nextFrame = now = 0;
  reduced = false;
  fine = true;
  decoding = Promise.resolve();
  pokes = [];
});
test.afterEach(() => cleanup());
test.after(() => vite.close());
function logo() {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale: "en-US",
        setLocale() {},
        t: (id, values) => translate("en-US", id, values),
      },
    },
    createElement(InteractiveBrandLogo),
  );
}
async function mount() {
  const view = render(createElement(StrictMode, null, logo()));
  view.container.querySelector("button").getBoundingClientRect = () => ({
    left: 0,
    top: 0,
    width: 56,
    height: 56,
  });
  // Let the dent map's decode() settle.
  await act(async () => {});
  return view;
}
function attribute(view, selector, name) {
  return view.container.querySelector(selector).getAttribute(name);
}
function filtered(view) {
  return view.container.querySelector("image").hasAttribute("filter");
}
function scale(view) {
  return Number(attribute(view, "feDisplacementMap", "scale"));
}
function move(x, y) {
  const event = new window.MouseEvent("pointermove", {
    clientX: x,
    clientY: y,
  });
  Object.defineProperty(event, "pointerType", { value: "mouse" });
  act(() => window.dispatchEvent(event));
}
function step(count = 1) {
  act(() => {
    for (let i = 0; i < count; i++) {
      now += 1000 / 60;
      const batch = [...frames.values()];
      frames.clear();
      for (const callback of batch) callback(now);
    }
  });
}
function offset(view) {
  return Number(
    view.container
      .querySelector("svg")
      .style.transform.match(/translate\(([-\d.]+)/)?.[1] ?? 0,
  );
}

test("logo approaches before contact, dents only the touched patch, and stops once settled", async () => {
  const view = await mount();
  move(80, 28);
  step(60);
  assert.ok(offset(view) > 5, "magnet pulls toward a nearby pointer");
  assert.equal(scale(view), 0);
  assert.equal(filtered(view), false, "no filter before contact");
  move(48, 28);
  step(90);
  assert.ok(scale(view) > 9);
  assert.equal(
    attribute(view, "image", "filter"),
    `url(#${attribute(view, "filter", "id")})`,
    "contact attaches the dent filter",
  );
  // Contact at (44, 28): the body follows 4 px toward a pointer 20 px right.
  assert.equal(Number(attribute(view, "feImage", "x")), 44 - 40);
  assert.equal(Number(attribute(view, "feImage", "y")), 28 - 40);
  const push = attribute(view, "feColorMatrix", "values").split(" ");
  assert.equal(Number(push[2]), 0.1882, "push toward the middle: 3 * 16 / 255");
  assert.equal(Number(push[7]), 0);
  const pixel = (col, row) =>
    mapPixels.slice((row * 80 + col) * 4, (row * 80 + col) * 4 + 4);
  assert.deepEqual(
    [...pixel(0, 0)],
    [128, 128, 0, 255],
    "far corner remains neutral",
  );
  assert.deepEqual(
    [...pixel(40, 40)],
    [128, 128, 255, 255],
    "falloff peaks at the contact",
  );
  assert.ok(pixel(48, 40)[0] > 140, "contact neighborhood deforms");
  assert.ok(pixel(40, 32)[1] < 116, "contact neighborhood deforms");
  assert.equal(frames.size, 0, "no perpetual animation after settling");
});

test("the first frame has a neutral map, the dent map is set once, and the filter is on only while a dent shows", async () => {
  // WebKit draws nothing for an element whose filter has an feImage without a
  // source or still loading (#590), and reloads the image whenever href changes.
  const first = renderToStaticMarkup(logo());
  assert.doesNotMatch(
    first,
    /<image\b[^>]*\sfilter=/,
    "first frame draws the logo unfiltered",
  );
  assert.match(
    first,
    /<feImage\b[^>]*\shref="data:image\/png;base64,[^"]+"/,
    "the map has a source before any effect runs",
  );
  assert.match(
    first,
    /<feFlood\b[^>]*\sflood-color="rgb\(128, 128, 128\)"/,
    "neutral wherever the moving map does not reach",
  );
  const view = await mount();
  const map = () => attribute(view, "feImage", "href");
  const source = map();
  assert.equal(
    source,
    "data:image/png;base64,fixture",
    "mount sets the dent map",
  );
  assert.equal(filtered(view), false);
  const draws = mapDraws;
  const places = new Set();
  for (const [x, y] of [
    [48, 28],
    [36, 40],
    [20, 18],
    [10, 34],
  ]) {
    move(x, y);
    step(12);
    assert.equal(filtered(view), true, "a dent shows");
    assert.equal(map(), source, "contact moves the map without reloading it");
    places.add(
      `${attribute(view, "feImage", "x")},${attribute(view, "feImage", "y")}`,
    );
  }
  assert.equal(places.size, 4, "the map follows the contact point");
  const button = view.container.querySelector("button");
  const pointer = (target, type) => {
    const event = new window.MouseEvent(type, { bubbles: true, button: 0 });
    Object.defineProperty(event, "pointerId", { value: 3 });
    act(() => target.dispatchEvent(event));
  };
  pointer(button, "pointerdown");
  step(90);
  assert.equal(filtered(view), false, "pressing lets the dent go");
  assert.equal(scale(view), 0);
  pointer(window, "pointerup");
  move(250, 250);
  step(150);
  assert.equal(frames.size, 0, "settling resets the logo");
  assert.equal(filtered(view), false);
  act(() => window.dispatchEvent(new window.Event("blur")));
  assert.equal(map(), source, "reset keeps the map");
  assert.equal(mapDraws, draws, "contact never redraws the map");
});

test("the dent waits until the map has decoded", async () => {
  let decoded;
  decoding = new Promise((resolve) => (decoded = resolve));
  const view = await mount();
  move(48, 28);
  step(30);
  assert.ok(offset(view) > 1, "the body still follows the pointer");
  assert.equal(filtered(view), false, "no filter before the map decodes");
  assert.equal(scale(view), 0);
  await act(async () => decoded());
  move(47, 28);
  step(30);
  assert.equal(filtered(view), true);
  assert.ok(scale(view) > 5);
});

test("leaving produces a small damped swing then restores the original logo and clears the frame", async () => {
  const view = await mount();
  move(48, 28);
  step(90);
  move(250, 250);
  const positions = [];
  const dents = [];
  for (let i = 0; i < 150; i++) {
    step();
    positions.push(offset(view));
    dents.push(filtered(view) ? scale(view) : null);
  }
  assert.ok(
    positions.some((x) => x < -0.1),
    "release overshoots gently",
  );
  assert.ok(
    dents.some((dent) => dent !== null && dent < -0.1),
    "the dent springs back past flat while the filter stays on",
  );
  assert.equal(
    dents.at(-1),
    null,
    "the filter comes off once the dent settles",
  );
  assert.equal(offset(view), 0);
  assert.equal(attribute(view, "feDisplacementMap", "scale"), "0");
  assert.equal(frames.size, 0);
});

test("reduced motion, coarse pointers and unmount prevent decorative animation", async () => {
  const view = await mount();
  reduced = true;
  move(48, 28);
  assert.equal(frames.size, 0);
  reduced = false;
  fine = false;
  move(48, 28);
  assert.equal(frames.size, 0);
  fine = true;
  move(48, 28);
  step(5);
  assert.ok(frames.size > 0);
  reduced = true;
  act(() =>
    media
      .get("(prefers-reduced-motion: reduce)")
      .dispatchEvent(new window.Event("change")),
  );
  assert.equal(frames.size, 0);
  assert.equal(offset(view), 0);
  reduced = false;
  move(48, 28);
  step();
  view.unmount();
  assert.equal(frames.size, 0);
  move(48, 28);
  assert.equal(frames.size, 0);
});

test("click pokes squash then bounce on an independent layer; repeated clicks replace and cleanup cancels", async () => {
  const view = await mount();
  const button = view.container.querySelector("button");
  assert.ok(button.getAttribute("aria-label"));
  move(48, 28);
  step(90);
  const transform = view.container.querySelector("svg").style.transform;
  act(() => button.click());
  assert.equal(pokes.length, 1);
  assert.equal(pokes[0].options.duration, 840);
  assert.match(pokes[0].keyframes[1].transform, /scale\(1.25, 0.52\)/);
  assert.match(pokes[0].keyframes[2].transform, /translateY\(-24px\)/);
  assert.equal(
    pokes[0].keyframes.at(-1).transform,
    "translateY(0) scale(1) rotate(0deg)",
  );
  assert.equal(
    view.container.querySelector("svg").style.transform,
    transform,
    "click does not overwrite magnetic motion",
  );
  act(() => button.click());
  assert.equal(pokes.length, 2);
  assert.equal(pokes[0].cancelled, true);
  reduced = true;
  act(() =>
    media
      .get("(prefers-reduced-motion: reduce)")
      .dispatchEvent(new window.Event("change")),
  );
  assert.equal(pokes[1].cancelled, true);
  act(() => button.click());
  assert.equal(pokes.length, 2, "reduced motion skips the click bounce");
  reduced = false;
  act(() => button.click());
  view.unmount();
  assert.equal(pokes[2].cancelled, true);
});

test("pointer down holds a squash until release, releasing outside rebounds once, and cancellation restores it", async () => {
  const view = await mount();
  const button = view.container.querySelector("button");
  const pointer = (target, type) => {
    const event = new window.MouseEvent(type, { bubbles: true, button: 0 });
    Object.defineProperty(event, "pointerId", { value: 7 });
    act(() => target.dispatchEvent(event));
  };
  pointer(button, "pointerdown");
  assert.equal(pokes.length, 1);
  assert.equal(pokes[0].options.duration, 110);
  assert.equal(pokes[0].options.fill, "forwards");
  assert.match(
    pokes[0].keyframes.at(-1).transform,
    /translateY\(13px\)/,
    "press sinks the body while keeping the button still",
  );
  assert.match(pokes[0].keyframes.at(-1).transform, /scale\(1.25, 0.52\)/);
  step(90);
  assert.equal(pokes.length, 1, "holding does not start a bounce");
  assert.equal(pokes[0].cancelled, false);
  pointer(window, "pointerup");
  assert.equal(pokes.length, 2);
  assert.equal(pokes[0].cancelled, true);
  assert.equal(pokes[1].options.duration, 720);
  assert.match(pokes[1].keyframes[1].transform, /translateY\(-24px\)/);
  move(250, 250);
  step(90);
  assert.equal(
    pokes[1].cancelled,
    false,
    "settled hover motion must not cancel an outside release jump",
  );
  act(() =>
    button.dispatchEvent(
      new window.MouseEvent("click", { bubbles: true, detail: 1 }),
    ),
  );
  assert.equal(
    pokes.length,
    2,
    "the pointer's click does not play a second bounce",
  );
  pointer(button, "pointerdown");
  pointer(window, "pointercancel");
  assert.equal(pokes[2].cancelled, true);
  assert.equal(offset(view), 0);
  reduced = true;
  pointer(button, "pointerdown");
  pointer(window, "pointerup");
  assert.equal(pokes.length, 3);
});
