// Transition T4: the notice and the Settings row that offer to import the
// old credentials the identity migration left for the user. Removed with the
// feature (frontend/src/features/legacy-import/).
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
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  NodeFilter: dom.window.NodeFilter,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, render, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { LegacyImportNotice, LegacyImportSettingsRow, useLegacyImport } =
  await vite.ssrLoadModule("/src/features/legacy-import/LegacyImport.tsx");
const { decodeLegacyCredentials } = await vite.ssrLoadModule(
  "/src/contracts/legacy-credentials.ts",
);
const { I18nProvider } = await vite.ssrLoadModule("/src/i18n/provider.tsx");

test.beforeEach(() => window.localStorage.setItem("metawork.locale", "en-US"));
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

/** A Host that answers the way src/app/identity_migration/legacy_import.zig does. */
function fakeHost(initial = {}, { failRequest = false } = {}) {
  const state = {
    items: 2,
    notice: true,
    requested: false,
    signIn: false,
    ...initial,
  };
  const calls = [];
  const client = {
    legacyCredentials: async (action) => {
      calls.push(action);
      if (action === "request") {
        if (failRequest) throw new Error("not recorded");
        state.requested = state.items > 0;
        state.notice = false;
      }
      if (action === "dismiss") state.notice = false;
      return { ...state };
    },
  };
  return { client, calls };
}

function mount(client, { open = true } = {}) {
  function Shell() {
    const control = useLegacyImport(client, true, "1");
    return createElement(
      "div",
      null,
      createElement(LegacyImportNotice, { control, open }),
      createElement(LegacyImportSettingsRow, { control, disabled: false }),
    );
  }
  return render(createElement(I18nProvider, null, createElement(Shell)));
}

function button(name) {
  return [...document.querySelectorAll("button")].find(
    (element) => element.textContent === name,
  );
}

test("the notice offers the import once and the Settings row keeps it", async () => {
  const host = fakeHost({ signIn: true });
  mount(host.client);
  await waitFor(() => assert.ok(button("Later")));
  assert.match(
    document.body.textContent,
    /\(2 in all\) that macOS lets this version read only after you confirm each one/,
  );
  assert.match(document.body.textContent, /Sign in again/);
  await act(async () => button("Later").click());
  await waitFor(() => assert.equal(button("Later"), undefined));
  assert.deepEqual(host.calls, ["describe", "dismiss"]);
  // Settings still offers it.
  assert.match(document.body.textContent, /Import from the previous version/);
  assert.match(document.body.textContent, /not yet imported: 2/);
  await act(async () => button("Import").click());
  await waitFor(() =>
    assert.match(document.body.textContent, /Quit and reopen MetaWork/),
  );
  assert.deepEqual(host.calls, ["describe", "dismiss", "request"]);
  assert.equal(button("Import").disabled, true);
});

test("importing from the notice arranges it for the next launch", async () => {
  const host = fakeHost();
  mount(host.client);
  await waitFor(() => assert.ok(button("Later")));
  const dialogImport = [...document.querySelectorAll("button")].filter(
    (element) => element.textContent === "Import",
  );
  await act(async () => dialogImport[0].click());
  await waitFor(() => assert.equal(button("Later"), undefined));
  assert.deepEqual(host.calls, ["describe", "request"]);
  assert.match(document.body.textContent, /Quit and reopen MetaWork/);
});

test("a request the Host could not record says so and can be tried again", async () => {
  const host = fakeHost({ notice: false }, { failRequest: true });
  mount(host.client);
  await waitFor(() => assert.ok(button("Import")));
  await act(async () => button("Import").click());
  await waitFor(() =>
    assert.match(document.body.textContent, /couldn't be arranged/),
  );
  assert.equal(button("Import").disabled, false);
});

test("nothing is shown where nothing waits, or while the shell keeps dialogs closed", async () => {
  const empty = fakeHost({ items: 0, notice: false });
  mount(empty.client);
  await waitFor(() => assert.deepEqual(empty.calls, ["describe"]));
  assert.equal(document.querySelectorAll("button").length, 0);
  cleanup();
  const waiting = fakeHost();
  mount(waiting.client, { open: false });
  await waitFor(() => assert.ok(button("Import")));
  assert.equal(button("Later"), undefined);
});

test("the Host's answer is read strictly", () => {
  assert.deepEqual(
    decodeLegacyCredentials({
      items: 1,
      notice: false,
      requested: true,
      signIn: false,
    }),
    { items: 1, notice: false, requested: true, signIn: false },
  );
  for (const value of [
    { items: -1, notice: false, requested: false, signIn: false },
    { items: 1.5, notice: false, requested: false, signIn: false },
    { items: 1, notice: false, requested: false },
    { items: 1, notice: false, requested: false, signIn: false, extra: 1 },
  ])
    assert.throws(() => decodeLegacyCredentials(value));
});
