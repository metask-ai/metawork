import assert from "node:assert/strict";
import test from "node:test";
import { join } from "node:path";
import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
});
const { render, screen, fireEvent, cleanup, act } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { MarketingCard } = await vite.ssrLoadModule(
  "/src/features/marketing/MarketingCard.tsx",
);
const { marketingOffers } = await vite.ssrLoadModule(
  "/src/app/marketing-offers.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const nativeSetTimeout = globalThis.setTimeout;
const nativeClearTimeout = globalThis.clearTimeout;
const timers = new Map();
let timerId = 100000;
function element(props = {}) {
  return createElement(
    I18nContext.Provider,
    {
      value: {
        locale: "en-US",
        setLocale() {},
        t: (id, values) => translate("en-US", id, values),
      },
    },
    createElement(MarketingCard, {
      offers: marketingOffers(
        (id, values) => translate("en-US", id, values),
        "en-US",
      ),
      onOpenMembership() {},
      onOpenInvitation() {},
      ...props,
    }),
  );
}
function tick() {
  const entries = [...timers.values()];
  timers.clear();
  entries.forEach((callback) => callback());
}
test.beforeEach(() => {
  globalThis.setTimeout = (callback, delay, ...args) => {
    if (delay !== 6000) return nativeSetTimeout(callback, delay, ...args);
    const id = timerId++;
    timers.set(id, callback);
    return id;
  };
  globalThis.clearTimeout = (id) => {
    if (timers.has(id)) timers.delete(id);
    else nativeClearTimeout(id);
  };
});
test.afterEach(() => {
  cleanup();
  timers.clear();
  globalThis.setTimeout = nativeSetTimeout;
  globalThis.clearTimeout = nativeClearTimeout;
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

test("marketing rotates every six seconds without invoking account actions", () => {
  let actions = 0;
  render(
    element({
      onOpenMembership() {
        actions++;
      },
      onOpenInvitation() {
        actions++;
      },
    }),
  );
  assert.ok(screen.getByRole("heading", { name: "Double your first top-up" }));
  assert.equal(timers.size, 1);
  act(tick);
  assert.ok(
    screen.getByRole("heading", { name: "A little extra with your top-up" }),
  );
  assert.ok(
    screen.getByText(
      "Top up ¥299, receive 3,390 U, including 400 U bonus credit.",
    ),
  );
  act(tick);
  act(tick);
  assert.ok(
    screen.getByRole("heading", { name: "Invite a friend, earn 20 U" }),
  );
  act(tick);
  assert.ok(screen.getByRole("heading", { name: "Double your first top-up" }));
  assert.equal(actions, 0);
});

test("marketing pauses on hover, focus and hidden settings", () => {
  const view = render(element());
  const card = screen.getByRole("complementary", { name: "Offers" });
  fireEvent.mouseEnter(card);
  assert.equal(timers.size, 0);
  fireEvent.mouseLeave(card);
  assert.equal(timers.size, 1);
  fireEvent.focus(screen.getByRole("button", { name: "Top up now" }));
  assert.equal(timers.size, 0);
  fireEvent.blur(screen.getByRole("button", { name: "Top up now" }), {
    relatedTarget: document.body,
  });
  assert.equal(timers.size, 1);
  view.rerender(element({ hidden: true }));
  assert.equal(timers.size, 0);
  assert.equal(screen.queryByRole("complementary"), null);
  view.unmount();
  assert.equal(timers.size, 0);
});

test("marketing closes inertly, reopens, and routes invitation separately", () => {
  let membership = 0;
  let invitation = 0;
  render(
    element({
      onOpenMembership() {
        membership++;
      },
      onOpenInvitation() {
        invitation++;
      },
    }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Dismiss offers" }));
  assert.equal(
    document.querySelector(".marketing-card").hasAttribute("inert"),
    true,
  );
  assert.equal(timers.size, 0);
  fireEvent.click(screen.getByRole("button", { name: "Show offers" }));
  fireEvent.click(
    screen.getByRole("button", { name: "Invite a friend, earn 20 U" }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Invite friends" }));
  assert.equal(invitation, 1);
  assert.equal(membership, 0);
  fireEvent.click(screen.getByRole("button", { name: "Show offers" }));
  fireEvent.click(
    screen.getByRole("button", { name: "Double your first top-up" }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Top up now" }));
  assert.equal(membership, 1);
  assert.equal(invitation, 1);
});
