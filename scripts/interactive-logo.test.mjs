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
  MutationObserver: dom.window.MutationObserver,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
let frames, nextFrame, now, pixels, reduced, fine;
let pokes;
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
    pixels = image.data;
  },
});
window.HTMLCanvasElement.prototype.toDataURL = () =>
  "data:image/png;base64,fixture";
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
  pixels = null;
  reduced = false;
  fine = true;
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
function mount() {
  const view = render(createElement(StrictMode, null, logo()));
  view.container.querySelector("button").getBoundingClientRect = () => ({
    left: 0,
    top: 0,
    width: 56,
    height: 56,
  });
  return view;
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

test("logo approaches before contact, dents only the touched patch, and stops once settled", () => {
  const view = mount();
  move(80, 28);
  step(60);
  assert.ok(offset(view) > 5, "magnet pulls toward a nearby pointer");
  assert.equal(
    Number(
      view.container.querySelector("feDisplacementMap").getAttribute("scale"),
    ),
    0,
  );
  assert.equal(pixels, null, "no local dent before contact");
  move(48, 28);
  step(90);
  assert.ok(
    Number(
      view.container.querySelector("feDisplacementMap").getAttribute("scale"),
    ) > 9,
  );
  assert.equal(
    view.container.querySelector("feImage").getAttribute("href"),
    "data:image/png;base64,fixture",
    "contact replaces the neutral map with the dent",
  );
  assert.equal(pixels[0], 128, "far corner remains neutral");
  assert.ok(
    pixels[((28 + 16) * 88 + 44 + 16) * 4] > 140,
    "contact neighborhood deforms",
  );
  assert.equal(frames.size, 0, "no perpetual animation after settling");
});

test("the displacement map has a source from the first frame and keeps one through reset", () => {
  // WebKit draws nothing for a filter whose feImage has no source.
  const source = /^data:image\/png;base64,./;
  const first =
    renderToStaticMarkup(logo()).match(
      /<feImage\b[^>]*\shref="([^"]*)"/,
    )?.[1] ?? "";
  assert.match(first, source, "markup carries the map before any effect runs");
  const view = mount();
  const map = () =>
    view.container.querySelector("feImage").getAttribute("href") ?? "";
  assert.equal(map(), first, "mounted logo starts on the neutral map");
  act(() => window.dispatchEvent(new window.Event("blur")));
  assert.match(map(), source, "reset before contact keeps a map");
  move(48, 28);
  step(90);
  assert.equal(map(), "data:image/png;base64,fixture");
  move(250, 250);
  step(150);
  assert.equal(frames.size, 0, "settling resets the logo");
  assert.match(map(), source, "reset after contact keeps a map");
  act(() => window.dispatchEvent(new window.Event("blur")));
  assert.match(map(), source, "a later reset keeps a map");
});

test("leaving produces a small damped swing then restores the original logo and clears the frame", () => {
  const view = mount();
  move(48, 28);
  step(90);
  move(250, 250);
  const positions = [];
  for (let i = 0; i < 150; i++) {
    step();
    positions.push(offset(view));
  }
  assert.ok(
    positions.some((x) => x < -0.1),
    "release overshoots gently",
  );
  assert.equal(offset(view), 0);
  assert.equal(
    view.container.querySelector("feDisplacementMap").getAttribute("scale"),
    "0",
  );
  assert.equal(frames.size, 0);
});

test("reduced motion, coarse pointers and unmount prevent decorative animation", () => {
  const view = mount();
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

test("click pokes squash then bounce on an independent layer; repeated clicks replace and cleanup cancels", () => {
  const view = mount();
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

test("pointer down holds a squash until release, releasing outside rebounds once, and cancellation restores it", () => {
  const view = mount();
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
