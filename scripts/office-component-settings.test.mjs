import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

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
  HTMLButtonElement: dom.window.HTMLButtonElement,
  HTMLTextAreaElement: dom.window.HTMLTextAreaElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { OfficeComponentSettings } = await vite.ssrLoadModule(
  "/src/features/settings/OfficeComponentSettings.tsx",
);
const { decodeOfficeComponent } = await vite.ssrLoadModule(
  "/src/bridge/office-component.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.after(async () => vite.close());
test.afterEach(() => cleanup());

const initial = {
  phase: "not_installed",
  revision: 1,
  reason: null,
  version: "0.3.2",
  python: "3.13.15",
  bytes: 2048,
  installedBytes: 8192,
  received: 0,
};
test("Settings reads local component state and starts one revision-bound download only on click", async () => {
  let view = initial;
  const calls = [];
  const client = {
    async describeOfficeComponent() {
      return view;
    },
    async changeOfficeComponent(generation, revision, action) {
      calls.push([generation, revision, action]);
      view =
        action === "cancel"
          ? { ...view, phase: "cancelled" }
          : { ...view, phase: "downloading", revision: 2, received: 512 };
      return true;
    },
  };
  const locale = "en-US";
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale,
          setLocale() {},
          t: (id, values) => translate(locale, id, values),
        },
      },
      createElement(OfficeComponentSettings, { client, generation: "83" }),
    ),
  );
  const install = await screen.findByRole("button", {
    name: "Download and install",
  });
  assert.match(screen.getByText(/Version 0.3.2/).textContent, /2,048 B/);
  assert.deepEqual(calls, []);
  fireEvent.click(install);
  await screen.findByRole("progressbar", { name: "Downloading" });
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  await waitFor(() =>
    assert.equal(screen.getByRole("status").textContent, "Cancelled"),
  );
  assert.deepEqual(calls, [
    ["83", 1, "install"],
    ["83", 2, "cancel"],
  ]);
});
test("component wire rejects an external URL and an impossible progress count", () => {
  assert.equal(decodeOfficeComponent(initial).bytes, 2048);
  assert.throws(() =>
    decodeOfficeComponent({ ...initial, url: "https://example.invalid" }),
  );
  assert.throws(() => decodeOfficeComponent({ ...initial, received: 2049 }));
});
