import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

const fixture = JSON.parse(
  readFileSync(
    "frontend/src/bridge/__fixtures__/workbench-snapshot.fixture",
    "utf8",
  ),
);
const modelError = JSON.parse(
  readFileSync("src/product/control/model_error.fixture", "utf8"),
);
const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
dom.window.PointerEvent ??= dom.window.MouseEvent;
// The app shell is under test here; the logo's canvas has its own tests.
dom.window.HTMLCanvasElement.prototype.getContext = () => null;
Object.assign(
  globalThis,
  Object.fromEntries(
    [
      "window",
      "document",
      "Node",
      "NodeFilter",
      "DocumentFragment",
      "Element",
      "HTMLElement",
      "HTMLButtonElement",
      "HTMLInputElement",
      "MutationObserver",
      "CustomEvent",
      "PointerEvent",
    ].map((key) => [key, key === "window" ? dom.window : dom.window[key]]),
  ),
);
Object.assign(globalThis, {
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
window.matchMedia = (media) => ({
  media,
  matches: false,
  addEventListener() {},
  removeEventListener() {},
});
for (const method of [
  "setPointerCapture",
  "releasePointerCapture",
  "scrollIntoView",
])
  HTMLElement.prototype[method] ??= () => {};
HTMLElement.prototype.hasPointerCapture ??= () => false;
globalThis.CSS ??= { escape: (value) => value.replace(/["\\]/g, "\\$&") };

const { act, cleanup, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
const { BridgeClient } = await vite.ssrLoadModule("/src/bridge/client.ts");
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.beforeEach(() => {
  window.localStorage.clear();
  window.sessionStorage.clear();
});
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

test("a model error is reported once without asking to attach the session", async (ctx) => {
  window.localStorage.setItem("metawork.model-setup-handled", "true");
  const snapshot = structuredClone(fixture);
  const run = structuredClone(fixture.tasks[0].runs[0]);
  Object.assign(run, {
    phase: "failed",
    activity: null,
    finishedAtUnixMs: String(Date.now() + 60_000),
    terminal: {
      outcome: "failed",
      cause: "provider_failure",
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      environmentFault: null,
      modelError: { ...modelError, category: "invalid_request" },
      feedback: { guidance: "none", reason: null, offerInputPreparation: true },
    },
  });
  const failed = structuredClone(fixture.tasks[0]);
  Object.assign(failed, {
    title: "Failed task",
    activeOperation: null,
    currentRunId: null,
    currentRunPhase: null,
    runs: [run],
  });
  failed.skillCatalog.availability = "unavailable";
  const other = structuredClone(failed);
  Object.assign(other, { id: "4", recentOrder: "2", title: "Other task" });
  other.runs = [];
  snapshot.tasks = [failed, other];
  let revision;
  const sent = [];
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onWorkbenchRevision: (callback) => {
      revision = callback;
      return () => {};
    },
    connect: async () => "1",
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => productStateFixture(snapshot, scope),
    readSkillScope: async () => null,
    submitFeedback: async (report) => {
      sent.push(report);
      return { requestId: "1", state: "sent", reportId: "report-1" };
    },
    describeFeedback: async () => ({ crashBytes: null, crashTaskId: null }),
  }))
    ctx.mock.method(BridgeClient.prototype, name, fn);
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(App),
    ),
  );
  await waitFor(() => assert.ok(revision));
  const user = userEvent.setup({ document: dom.window.document });
  const open = async (title) =>
    user.click(
      (await screen.findAllByRole("button", { name: new RegExp(title) }))[0],
    );

  await open("Failed task");
  await waitFor(() => assert.equal(sent.length, 1));
  assert.equal(sent[0].kind, "error");
  assert.equal(sent[0].diagnostics.category, "invalid_request");
  assert.equal(sent[0].transcript, undefined);
  // No notice offers to attach the session, above the composer or anywhere.
  assert.equal(document.querySelectorAll(".feedback-notice").length, 0);
  // A boolean: a failed assertion on a jsdom node would print the window.
  assert.equal(
    screen.queryByRole("button", { name: /attach/i }) !== null,
    false,
  );

  // A new revision, another Task and back again report the Run no more.
  snapshot.revision = String(BigInt(snapshot.revision) + 1n);
  await act(async () =>
    revision(snapshot.revision, snapshot.securityEpoch ?? "1"),
  );
  await open("Other task");
  await open("Failed task");
  await screen.findAllByRole("button", { name: /Failed task/ });
  assert.equal(sent.length, 1);
  assert.equal(document.querySelectorAll(".feedback-notice").length, 0);
});
