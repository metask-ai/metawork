import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

// How busy the Metask models are, from the Host's answer to what the model
// menu shows: useModelLoad with the menu it serves, under a HostProvider
// whose connection never talks to a Host.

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
  HTMLInputElement: dom.window.HTMLInputElement,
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

const { act, cleanup, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { decodeModelLoad } = await vite.ssrLoadModule(
  "/src/contracts/model-load.ts",
);
const { useModelLoad } = await vite.ssrLoadModule(
  "/src/features/composer/hooks/model-load.ts",
);
const { ModelSelector } = await vite.ssrLoadModule(
  "/src/features/composer/ModelSelector.tsx",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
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

const model = (sourceId, modelId) => ({
  selectionId: `${sourceId}/${modelId}`,
  modelRef: { sourceId, modelId },
  displayName: modelId,
  ...(sourceId !== "metask" && { group: "custom" }),
});
const catalog = [
  model("metask", "calm"),
  model("metask", "busy"),
  model("metask", "congested"),
  model("metask", "recovering"),
  model("metask", "gone"),
  model("metask", "unlisted"),
  model("mine", "busy"),
];
const levels = [
  { modelId: "calm", level: "normal" },
  { modelId: "busy", level: "busy" },
  { modelId: "congested", level: "congested" },
  { modelId: "recovering", level: "recovering" },
  { modelId: "gone", level: "unavailable" },
];
const ready = (models) => ({ requestId: "1", state: "ready", models });

function Menu({ options, accountId }) {
  const load = useModelLoad(options, accountId);
  return createElement(ModelSelector, {
    label: "Model",
    options: load.options,
    selectedId: options[0].selectionId,
    editable: true,
    disabled: false,
    pending: false,
    onSelect() {},
    onMenuShownChange: load.onMenuShownChange,
  });
}

/** The menu of an account; `reads` lists every read of the Host's answer. */
async function start(ctx, { options = catalog, accountId = "ada" } = {}) {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const reads = [];
  const client = {
    models: {
      readLoad(generation) {
        const reply = deferred();
        reads.push({ generation, ...reply });
        return reply.promise;
      },
    },
  };
  const i18n = {
    locale: "en-US",
    setLocale() {},
    t: (id, values) => translate("en-US", id, values),
  };
  const tree = (props) =>
    createElement(
      I18nContext.Provider,
      { value: i18n },
      createElement(
        HostProvider,
        { client },
        createElement(Menu, { options, accountId, ...props }),
      ),
    );
  const view = render(tree());
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  const user = userEvent.setup({ document });
  const trigger = screen.getByRole("combobox", { name: "Model" });
  return {
    reads,
    raise,
    user,
    rerender: (props) => view.rerender(tree(props)),
    async open() {
      await user.click(trigger);
      await screen.findByRole("listbox");
    },
    async close() {
      await user.keyboard("{Escape}");
      await waitFor(() =>
        assert.equal(screen.queryAllByRole("listbox").length, 0),
      );
    },
  };
}

/** Each row's load icon by its name, or null; `undefined` without a place. */
const icons = () =>
  screen.getAllByRole("option").map((row) => {
    const slot = row.querySelector(".model-picker-load-slot");
    if (!slot) return undefined;
    return (
      slot.querySelector(".model-picker-load")?.getAttribute("aria-label") ??
      null
    );
  });

/** What the details say of a row's load, or null without that line. */
async function detailOf(user, index) {
  await user.hover(screen.getAllByRole("option")[index]);
  await user.click(screen.getByRole("button", { name: "Model details" }));
  const detail = await screen.findByRole("complementary", {
    name: "Model details",
  });
  const text =
    within(detail).queryByText("Current load")?.nextElementSibling
      ?.textContent ?? null;
  await user.click(
    within(detail).getByRole("button", { name: "Back to models" }),
  );
  return text;
}

test("the Host's answer decodes strictly and keeps the gateway's five levels", () => {
  // The document the Host's own encoder test writes.
  const fixture = JSON.parse(
    readFileSync(
      new URL("../src/bridge/model_load.fixture", import.meta.url),
      "utf8",
    ),
  );
  assert.deepEqual(decodeModelLoad(fixture), fixture);
  assert.deepEqual(
    fixture.models.map(({ level }) => level),
    ["normal", "busy", "congested", "recovering", "unavailable"],
  );
  for (const state of ["ready", "superseded", "unavailable"])
    assert.equal(
      decodeModelLoad({ ...fixture, state, models: [] }).state,
      state,
    );
  for (const broken of [
    { ...fixture, requestId: "0" },
    { ...fixture, state: "stale" },
    { ...fixture, sampledAt: "now" },
    { ...fixture, models: null },
    { ...fixture, models: [{ modelId: "a", level: "idle" }] },
    { ...fixture, models: [{ modelId: "a" }] },
  ])
    assert.throws(() => decodeModelLoad(broken));
});

test("the menu shows each Metask model's level and nothing of a user's own", async (ctx) => {
  const app = await start(ctx);
  assert.equal(app.reads.length, 0);
  await app.open();
  assert.equal(app.reads.length, 1);
  assert.equal(app.reads[0].generation, "1");
  await act(async () => app.reads[0].resolve(ready(levels)));
  assert.deepEqual(icons(), [
    null,
    "Busy",
    "Congested",
    "Recovering",
    "Unavailable",
    null,
    null,
  ]);
  const details = [];
  for (const index of catalog.keys())
    details.push(await detailOf(app.user, index));
  assert.deepEqual(details, [
    "Normal",
    "Busy",
    "Congested",
    "Recovering",
    "Unavailable",
    "Not provided",
    null,
  ]);
  assert.equal(app.reads.length, 1);
});

test("a late answer adds only what is inside places the menu already had", async (ctx) => {
  const app = await start(ctx);
  await app.open();
  const popup = document.querySelector(".model-picker-popup");
  const shape = () => ({
    // What the stylesheet lays the menu out by.
    popup: [
      popup.dataset.metrics,
      popup.dataset.detailPlacement,
      popup.dataset.detailsActive,
    ],
    rows: screen
      .getAllByRole("option")
      .map((row) => [...row.children].map(({ className }) => className)),
  });
  const before = shape();
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
  assert.equal((await detailOf(app.user, 1)).trim(), "");
  await app.user.hover(screen.getAllByRole("option")[0]);
  await act(async () => app.reads[0].resolve(ready(levels)));
  assert.equal(icons()[1], "Busy");
  assert.deepEqual(shape(), before);
});

test("a failed read shows only in the details of Metask models", async (ctx) => {
  for (const answer of [
    (read) => read.reject(new Error("timed out")),
    (read) =>
      read.resolve({ requestId: "1", state: "unavailable", models: [] }),
  ]) {
    const app = await start(ctx);
    await app.open();
    await act(async () => answer(app.reads[0]));
    assert.deepEqual(
      icons(),
      catalog.map(() => null),
    );
    assert.equal(await detailOf(app.user, 1), "Couldn't check");
    assert.equal(await detailOf(app.user, 6), null);
    for (const row of screen.getAllByRole("option"))
      assert.equal(row.getAttribute("aria-disabled"), null);
    // No retry of its own while the menu stays open.
    assert.equal(app.reads.length, 1);
    cleanup();
    ctx.mock.restoreAll();
  }
});

test("an empty answer is not a failure", async (ctx) => {
  const app = await start(ctx);
  await app.open();
  await act(async () => app.reads[0].resolve(ready([])));
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
  assert.equal(await detailOf(app.user, 1), "Not provided");
});

test("each opening asks once and shows no level of an earlier one", async (ctx) => {
  const app = await start(ctx);
  await app.open();
  await act(async () => app.reads[0].resolve(ready(levels)));
  assert.equal(icons()[1], "Busy");
  // New options, as a snapshot brings them, ask nothing again.
  await act(async () => app.rerender({ options: [...catalog] }));
  assert.equal(app.reads.length, 1);
  assert.equal(icons()[1], "Busy");
  await app.close();
  assert.equal(app.reads.length, 1);

  await app.open();
  assert.equal(app.reads.length, 2);
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
  await app.close();
  await app.open();
  assert.equal(app.reads.length, 3);
  // The answer to the opening before does not stand in for this one's.
  await act(async () => app.reads[1].resolve(ready(levels)));
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
  await act(async () =>
    app.reads[2].resolve(ready([{ modelId: "calm", level: "congested" }])),
  );
  assert.equal(icons()[0], "Congested");
});

test("another account never sees the level or the late answer of the one before", async (ctx) => {
  const app = await start(ctx);
  await app.open();
  await act(async () => app.reads[0].resolve(ready(levels)));
  await act(async () => app.rerender({ accountId: "bea" }));
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
  assert.equal(app.reads.length, 2);
  await act(async () => app.rerender({ accountId: "cyd" }));
  await act(async () => app.reads[1].resolve(ready(levels)));
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
  // A sign-in the Host has already moved on from counts the same.
  await app.raise("onSecurityInvalidated", "2", "1");
  await act(async () => app.reads[2].resolve(ready(levels)));
  assert.deepEqual(
    icons(),
    catalog.map(() => null),
  );
});

test("without a Metask account or model the menu asks nothing and keeps its look", async (ctx) => {
  for (const props of [
    { accountId: "" },
    { options: [model("mine", "busy"), model("mine", "calm")] },
  ]) {
    const app = await start(ctx, props);
    await app.open();
    assert.equal(app.reads.length, 0);
    assert.ok(icons().every((icon) => icon === undefined));
    assert.equal(await detailOf(app.user, 1), null);
    cleanup();
    ctx.mock.restoreAll();
  }
});
