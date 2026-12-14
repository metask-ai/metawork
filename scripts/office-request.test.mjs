import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { readFileSync } from "node:fs";
import { createElement } from "react";
import { createServer } from "vite";

import { productViewFixture } from "./test-support/product-view-fixture.mjs";

// A Task's Office card as the app composes it under a Run
// (OfficeRunRequest): it renders the Host's snapshot facts only, and its
// answer runs through useHostCommand in the generation that sent it.

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  Event: dom.window.Event,
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
const { act, cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { OfficeRunRequest } = await vite.ssrLoadModule(
  "/src/features/office/OfficeRequestCard.tsx",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { decodeAppSnapshot, decodeOfficeComponent } = await vite.ssrLoadModule(
  "/src/contracts/decode-contracts.ts",
);
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

const notInstalled = {
  phase: "not_installed",
  reason: null,
  revision: 3,
  version: "2026.12.12",
  python: "3.14.11",
  bytes: "41943040",
  installedBytes: "167772160",
  received: "0",
  actions: ["install"],
};
const request = { runId: "7", canDecline: true, canContinue: false };

/**
 * The Run's slot under a HostProvider whose connection never talks to a
 * Host: the test raises its callbacks, ends each wait for a committed view
 * (`refreshes`), and reads what the card sent (`sent`).
 */
async function renderCard(ctx, props, { locale = "en-US", reply } = {}) {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const refreshes = [];
  ctx.mock.method(AppConnection.prototype, "refresh", () => {
    const gate = deferred();
    refreshes.push(gate);
    return gate.promise;
  });
  const sent = [];
  const client = {
    office: {
      answerRequest: (...values) => {
        sent.push(values);
        return reply?.(...values) ?? Promise.resolve({ accepted: true });
      },
    },
  };
  const view = (next) =>
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale,
          setLocale() {},
          t: (id, values) => translate(locale, id, values),
        },
      },
      createElement(
        HostProvider,
        { client },
        createElement(OfficeRunRequest, {
          component: notInstalled,
          request,
          taskId: "3",
          runId: "7",
          disabled: false,
          ...next,
        }),
      ),
    );
  const rendered = render(view(props));
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return {
    raise,
    refreshes,
    sent,
    rerender: (next) => rendered.rerender(view({ ...props, ...next })),
  };
}

const button = (name) => screen.queryByRole("button", { name });
const card = () => screen.queryByRole("region", { name: "Office component" });

test("the card shows the snapshot's facts and offers only what the Host published", async (ctx) => {
  const { sent, rerender } = await renderCard(ctx, {});
  assert.match(
    card().textContent,
    /2026\.12\.12, Python 3\.14\.11\): a 40\.0 MB download, 160\.0 MB once installed/,
  );
  assert.ok(button("Download"));
  assert.ok(button("Not now"));
  assert.equal(button("Continue"), null);
  // Mounting asks the Host nothing; the card is the snapshot's.
  assert.deepEqual(sent, []);

  // Ready: the component offers nothing, the request offers to continue.
  rerender({
    component: { ...notInstalled, phase: "ready", actions: [] },
    request: { runId: "7", canDecline: true, canContinue: true },
  });
  assert.equal(button("Download"), null);
  assert.ok(button("Continue"));
  // A failed download offers a retry and names why.
  rerender({
    component: {
      ...notInstalled,
      phase: "failed",
      reason: "network",
      actions: ["install"],
    },
  });
  assert.ok(button("Retry"));
  assert.match(card().textContent, /The network could not be reached\./);
  // Downloading: progress and the Host's cancel, nothing else.
  rerender({
    component: {
      ...notInstalled,
      phase: "downloading",
      received: "10485760",
      actions: ["cancel"],
    },
    request: { runId: "7", canDecline: false, canContinue: false },
  });
  assert.match(card().textContent, /Downloading… 10\.0 MB of 40\.0 MB/);
  assert.deepEqual(
    screen.getAllByRole("button").map((b) => b.textContent),
    ["Cancel download"],
  );
  assert.deepEqual(sent, []);
});

test("the card shows only under the Run that raised the request", async (ctx) => {
  const { rerender } = await renderCard(ctx, { runId: "6" });
  assert.equal(card(), null);
  rerender({ runId: "7" });
  assert.ok(card());
  rerender({ request: null });
  assert.equal(card(), null);
});

test("a download is sent once for the revision shown, and the card waits for the committed view", async (ctx) => {
  const { refreshes, sent } = await renderCard(ctx, {});
  // Both clicks land before React renders the first one's pending state.
  const download = button("Download");
  act(() => {
    download.click();
    download.click();
  });
  assert.deepEqual(sent, [["3", "7", 3, "install", null]]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(button("Download").disabled, true);
  await act(async () => refreshes[0].resolve());
  assert.equal(button("Download").disabled, false);
  assert.equal(screen.queryByRole("alert"), null);
});

test("continuing sends the sentence of the interface language", async (ctx) => {
  const ready = { ...notInstalled, phase: "ready", actions: [] };
  const continuing = { runId: "7", canDecline: true, canContinue: true };
  for (const [locale, label, text] of [
    [
      "en-US",
      "Continue",
      "I approved the Office component download. Continue the Office task.",
    ],
    ["zh-CN", "继续", "我已同意下载 Office 组件，请继续完成 Office 任务。"],
  ]) {
    const { refreshes, sent } = await renderCard(
      ctx,
      { component: ready, request: continuing },
      { locale },
    );
    fireEvent.click(button(label));
    fireEvent.click(button(label));
    assert.deepEqual(sent, [["3", "7", 3, "continue", text]]);
    await waitFor(() => assert.equal(refreshes.length, 1));
    await act(async () => refreshes[0].resolve());
    cleanup();
  }
});

test("a refused answer changes nothing, and a failed one says so", async (ctx) => {
  let outcome = Promise.resolve({ accepted: false });
  const { refreshes, sent } = await renderCard(
    ctx,
    {},
    { reply: () => outcome },
  );
  fireEvent.click(button("Not now"));
  await waitFor(() => assert.equal(refreshes.length, 1));
  await act(async () => refreshes[0].resolve());
  assert.equal(screen.queryByRole("alert"), null);
  assert.ok(button("Not now"));
  outcome = Promise.reject(new Error("unavailable"));
  fireEvent.click(button("Not now"));
  await waitFor(() => assert.equal(refreshes.length, 2));
  await act(async () => refreshes[1].resolve());
  await waitFor(() => assert.ok(screen.getByRole("alert")));
  assert.equal(sent.length, 2);
});

test("a card in a newer generation has nothing in flight, and the old result shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderCard(
    ctx,
    {},
    { reply: () => reply.promise },
  );
  fireEvent.click(button("Download"));
  assert.equal(button("Download").disabled, true);
  await raise("onGeneration", "2");
  assert.equal(button("Download").disabled, false);
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(refreshes.length, 0);
  assert.equal(screen.queryByRole("alert"), null);
});

test("the snapshot decoder holds the component's facts and the card to the Task's latest Run", () => {
  assert.deepEqual(decodeOfficeComponent(notInstalled), notInstalled);
  for (const broken of [
    { ...notInstalled, reason: "network" },
    { ...notInstalled, actions: ["install", "install"] },
    { ...notInstalled, actions: ["reinstall"] },
    { ...notInstalled, revision: -1 },
    { ...notInstalled, bytes: 41943040 },
  ])
    assert.throws(() => decodeOfficeComponent(broken));
  const state = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/app-snapshot.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const latest = state.tasks[0].runs.at(-1).id;
  const wire = (officeRequest) =>
    productViewFixture({
      ...state,
      officeRequest,
      officeComponent: notInstalled,
    });
  const decoded = decodeAppSnapshot(
    wire({ runId: latest, canDecline: true, canContinue: false }),
  );
  assert.deepEqual(decoded.taskPage.officeRequest, {
    runId: latest,
    canDecline: true,
    canContinue: false,
  });
  assert.equal(decoded.officeComponent.phase, "not_installed");
  assert.equal(decodeAppSnapshot(wire(null)).taskPage.officeRequest, null);
  assert.throws(() =>
    decodeAppSnapshot(
      wire({
        runId: String(BigInt(latest) + 1n),
        canDecline: true,
        canContinue: false,
      }),
    ),
  );
});
