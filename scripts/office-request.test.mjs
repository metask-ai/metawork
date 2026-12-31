import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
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
const { OfficeRunRequest, OfficeRequestCard } = await vite.ssrLoadModule(
  "/src/features/office/OfficeRequestCard.tsx",
);
const { useOfficeRequestCommands } = await vite.ssrLoadModule(
  "/src/features/office/hooks.ts",
);
const { OfficeRequests } = await vite.ssrLoadModule(
  "/src/services/requests/office.ts",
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
const { appReducer, initialAppState } = await vite.ssrLoadModule(
  "/src/stores/store.ts",
);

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
  cancelledStage: null,
  actions: ["install"],
};
const request = {
  runId: "7",
  requestId: "2",
  canDecline: true,
};

/** The card left mounted across generations, as a keyless parent would. */
function UnkeyedCard(props) {
  const commands = useOfficeRequestCommands();
  return createElement(OfficeRequestCard, {
    ...props,
    onAnswer: commands.answer,
  });
}

/**
 * The Run's slot under a HostProvider whose connection never talks to a
 * Host: the test raises its callbacks, ends each wait for a committed view
 * (`refreshes`), and reads what the card sent (`sent`).
 */
async function renderCard(
  ctx,
  props,
  { locale = "en-US", reply, view = OfficeRunRequest } = {},
) {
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
  const tree = (next) =>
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
        createElement(view, {
          component: notInstalled,
          request,
          taskId: "3",
          runId: "7",
          disabled: false,
          ...next,
        }),
      ),
    );
  const rendered = render(tree(props));
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return {
    raise,
    refreshes,
    sent,
    rerender: (next) => rendered.rerender(tree({ ...props, ...next })),
  };
}

const button = (name) => screen.queryByRole("button", { name });
const card = () => screen.queryByRole("region", { name: "Office component" });
const buttons = () =>
  screen.queryAllByRole("button").map((each) => each.textContent);

test("the card shows the snapshot's facts and offers only what the Host published", async (ctx) => {
  const { sent, rerender } = await renderCard(ctx, {});
  assert.match(
    card().textContent,
    /2026\.12\.12, Python 3\.14\.11\): a 40\.0 MB download, 160\.0 MB once installed/,
  );
  assert.deepEqual(buttons(), ["Download", "Don't download now"]);
  // Mounting asks the Host nothing; the card is the snapshot's.
  assert.deepEqual(sent, []);

  assert.match(card().textContent, /goes on by itself once it is installed\./);
  // Failed: a retry and why, or without it.
  rerender({
    component: {
      ...notInstalled,
      phase: "failed",
      reason: "network",
      actions: ["install"],
    },
  });
  assert.deepEqual(buttons(), ["Retry", "Don't download now"]);
  assert.match(card().textContent, /The network could not be reached\./);
  // Damaged: repair and why.
  rerender({
    component: {
      ...notInstalled,
      phase: "repair_required",
      reason: "checksum",
      actions: ["repair"],
    },
  });
  assert.deepEqual(buttons(), ["Repair", "Don't download now"]);
  assert.match(card().textContent, /needs repair\.A downloaded file did not/);
  assert.deepEqual(sent, []);
});

test("downloading shows progress as a progress bar, and only the phase is announced", async (ctx) => {
  const { rerender } = await renderCard(ctx, {
    component: {
      ...notInstalled,
      phase: "downloading",
      received: "10485760",
      actions: ["cancel"],
    },
    request: { ...request, canDecline: false },
  });
  const progress = screen.getByRole("progressbar", {
    name: "Download progress",
  });
  assert.equal(progress.getAttribute("aria-valuenow"), "10485760");
  assert.equal(progress.getAttribute("aria-valuemax"), "41943040");
  assert.equal(progress.getAttribute("aria-valuetext"), "10.0 MB of 40.0 MB");
  const live = card().querySelectorAll("[aria-live]");
  assert.equal(live.length, 1);
  assert.equal(live[0].textContent, "Downloading…");
  assert.ok(!card().hasAttribute("aria-live"));
  // The region's name is its title, read once.
  assert.equal(
    card().getAttribute("aria-labelledby"),
    card().querySelector("strong").id,
  );
  assert.deepEqual(buttons(), ["Cancel download"]);
  // Verifying and installing cancel the installation, not a download.
  for (const phase of ["verifying", "installing"]) {
    rerender({
      component: { ...notInstalled, phase, actions: ["cancel"] },
      request: { ...request, canDecline: false },
    });
    assert.deepEqual(buttons(), ["Cancel installation"]);
    assert.ok(screen.queryByRole("progressbar") === null);
  }
  // A cancellation says how far it got.
  rerender({
    component: {
      ...notInstalled,
      phase: "cancelled",
      cancelledStage: "installing",
      actions: ["install"],
    },
    request,
  });
  assert.match(card().textContent, /The installation was cancelled\./);
  rerender({
    component: {
      ...notInstalled,
      phase: "cancelled",
      cancelledStage: "downloading",
      actions: ["install"],
    },
  });
  assert.match(card().textContent, /The download was cancelled\./);
});

test("the card speaks the interface language", async (ctx) => {
  const { rerender } = await renderCard(ctx, {}, { locale: "zh-CN" });
  const zhCard = () => screen.getByRole("region", { name: "Office 组件" });
  assert.match(zhCard().textContent, /下载 40\.0 MB，安装后占用 160\.0 MB/);
  assert.deepEqual(buttons(), ["下载", "暂不下载"]);
  rerender({
    component: { ...notInstalled, phase: "installing", actions: ["cancel"] },
    request: { ...request, canDecline: false },
  });
  assert.match(zhCard().textContent, /正在安装…/);
  assert.deepEqual(buttons(), ["取消安装"]);
  rerender({
    component: {
      ...notInstalled,
      phase: "cancelled",
      cancelledStage: "downloading",
      actions: ["install"],
    },
    request,
  });
  assert.match(zhCard().textContent, /已取消下载。/);
  assert.deepEqual(buttons(), ["重试", "暂不下载"]);
});

test("a disabled card offers nothing to click", async (ctx) => {
  await renderCard(ctx, { disabled: true });
  assert.ok(button("Download").disabled);
  assert.ok(button("Don't download now").disabled);
});

test("the card shows only under the Run that waits", async (ctx) => {
  const { rerender } = await renderCard(ctx, { runId: "6" });
  assert.ok(card() === null);
  rerender({ runId: "7" });
  assert.ok(card() !== null);
  rerender({ request: null });
  assert.ok(card() === null);
});

test("a download is sent once for the revision shown, and the card waits for the committed view", async (ctx) => {
  const { refreshes, sent } = await renderCard(ctx, {});
  // Both clicks land before React renders the first one's pending state.
  const download = button("Download");
  act(() => {
    download.click();
    download.click();
  });
  assert.deepEqual(sent, [["3", "7", "2", 3, "install"]]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.ok(button("Download").disabled);
  await act(async () => refreshes[0].resolve());
  assert.ok(!button("Download").disabled);
  assert.ok(screen.queryByRole("alert") === null);
});

test("a card for a new request has nothing of the earlier one in flight, and answers for itself", async (ctx) => {
  const reply = deferred();
  const { rerender, sent } = await renderCard(
    ctx,
    {},
    { reply: () => reply.promise },
  );
  fireEvent.click(button("Don't download now"));
  assert.ok(button("Download").disabled);
  // The Run went on and asked again.
  rerender({ request: { ...request, requestId: "3" } });
  assert.ok(!button("Download").disabled);
  fireEvent.click(button("Download"));
  assert.deepEqual(sent, [
    ["3", "7", "2", 3, "decline"],
    ["3", "7", "3", 3, "install"],
  ]);
});

test("an answer the Host does not take says so, and a failed one too", async (ctx) => {
  let outcome = Promise.resolve({ accepted: false });
  const { refreshes, sent } = await renderCard(
    ctx,
    {},
    { reply: () => outcome },
  );
  fireEvent.click(button("Don't download now"));
  await waitFor(() => assert.equal(refreshes.length, 1));
  await act(async () => refreshes[0].resolve());
  await waitFor(() =>
    assert.equal(
      screen.getByRole("alert").textContent,
      "That did not go through. The card shows what is true now.",
    ),
  );
  outcome = Promise.reject(new Error("unavailable"));
  fireEvent.click(button("Don't download now"));
  await waitFor(() => assert.equal(refreshes.length, 2));
  await act(async () => refreshes[1].resolve());
  await waitFor(() =>
    assert.equal(
      screen.getByRole("alert").textContent,
      "The action could not be completed.",
    ),
  );
  assert.equal(sent.length, 2);
});

test("a card in a newer generation has nothing in flight", async (ctx) => {
  const reply = deferred();
  const { raise } = await renderCard(ctx, {}, { reply: () => reply.promise });
  fireEvent.click(button("Download"));
  assert.ok(button("Download").disabled);
  await raise("onGeneration", "2");
  assert.ok(!button("Download").disabled);
});

test("an older generation's result shows nothing on the card that sent it", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderCard(
    ctx,
    {},
    { reply: () => reply.promise, view: UnkeyedCard },
  );
  fireEvent.click(button("Download"));
  assert.ok(button("Download").disabled);
  await raise("onGeneration", "2");
  // The same card instance, still waiting on the old generation's call.
  await act(async () => reply.resolve({ accepted: false }));
  await waitFor(() => assert.ok(!button("Download").disabled));
  assert.equal(refreshes.length, 0);
  assert.ok(screen.queryByRole("alert") === null);
});

test("the snapshot decoder holds the component's facts and the card to the Task's latest Run", () => {
  assert.deepEqual(decodeOfficeComponent(notInstalled), notInstalled);
  for (const broken of [
    { ...notInstalled, reason: "network" },
    { ...notInstalled, actions: ["install", "install"] },
    { ...notInstalled, actions: ["reinstall"] },
    { ...notInstalled, revision: -1 },
    { ...notInstalled, bytes: 41943040 },
    { ...notInstalled, cancelledStage: "downloading" },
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
    productViewFixture({ ...state, officeRequest });
  const decoded = decodeAppSnapshot(wire({ ...request, runId: latest }));
  assert.deepEqual(decoded.taskPage.officeRequest, {
    ...request,
    runId: latest,
  });
  assert.equal(decodeAppSnapshot(wire(null)).taskPage.officeRequest, null);
  for (const broken of [
    { ...request, runId: String(BigInt(latest) + 1n) },
    { ...request, runId: latest, requestId: "0" },
    { ...request, runId: latest, canContinue: true },
  ])
    assert.throws(() => decodeAppSnapshot(wire(broken)));
});

test("the fixtures Product Control wrote carry a real Office request and component", () => {
  const view = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/product-view.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const decoded = decodeAppSnapshot(view);
  assert.ok(decoded.taskPage.officeRequest !== null);
  assert.equal(
    decoded.taskPage.officeRequest.runId,
    decoded.taskPage.runManifest.at(-1).id,
  );
  assert.equal(decoded.officeComponent.phase, "not_installed");
  assert.deepEqual(decoded.officeComponent.actions, ["install"]);
});

test("the store keeps an unchanged card, so its slot keeps its callback", () => {
  const view = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/product-view.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const accept = (state, revision, officeRequest) =>
    appReducer(state, {
      type: "snapshot.accepted",
      snapshot: decodeAppSnapshot({
        ...view,
        revision,
        taskPage: {
          ...view.taskPage,
          officeRequest: officeRequest ?? view.taskPage.officeRequest,
        },
      }),
      receivedAt: Number(revision),
    });
  const first = accept(initialAppState, "1");
  const card = first.snapshot.taskPage.officeRequest;
  assert.ok(card !== null);
  // A later snapshot that decodes the same card keeps the object.
  const second = accept(first, "2");
  assert.ok(second.snapshot.taskPage.officeRequest === card);
  // A changed card is the new one.
  const declined = accept(second, "3", {
    ...view.taskPage.officeRequest,
    canDecline: false,
  });
  assert.ok(declined.snapshot.taskPage.officeRequest !== card);
  assert.equal(declined.snapshot.taskPage.officeRequest.canDecline, false);
});

test("the client sends the payload the Host's dispatcher test decodes", async () => {
  const sent = [];
  const requests = new OfficeRequests(async (command, payload) => {
    sent.push([command, JSON.stringify(payload)]);
    return { accepted: false };
  });
  assert.deepEqual(await requests.answerRequest("3", "7", "2", 1, "install"), {
    accepted: false,
  });
  // The same literal src/bridge/dispatcher.zig's Office test dispatches.
  assert.deepEqual(sent, [
    [
      "metawork.office.answerRequest",
      '{"taskId":"3","runId":"7","requestId":"2","revision":1,"action":"install"}',
    ],
  ]);
  await assert.rejects(() =>
    new OfficeRequests(async () => ({ accepted: "yes" })).answerRequest(
      "3",
      "7",
      "2",
      1,
      "install",
    ),
  );
});
