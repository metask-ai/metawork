import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The Task panel as the whole App runs it (features/task-panel): the review
// of a Run's file changes and what it registers as an output. The
// AppConnection never talks to a Host: the test raises its callbacks, so a
// snapshot, a new generation and the session's availability happen where
// the test says. The client still connects at its native bridge, which
// answers each panel command by name, the same however the client sends it.

const fixture = JSON.parse(
  readFileSync(
    "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
    "utf8",
  ),
);
const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
dom.window.PointerEvent ??= dom.window.MouseEvent;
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
  "scrollTo",
])
  HTMLElement.prototype[method] ??= () => {};
HTMLElement.prototype.hasPointerCapture ??= () => false;
globalThis.CSS ??= { escape: (value) => value.replace(/["\\]/g, "\\$&") };

const { act, cleanup, fireEvent, render, waitFor } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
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

const t = (id, values) => translate("en-US", id, values);
const command = {
  connect: "metawork.events.connect",
  diff: "metawork.files.diff",
  registerOutput: "metawork.outputs.register",
  openLink: "metawork.host.links.openExternal",
  openPage: "metawork.host.webPages.open",
  placePage: "metawork.host.webPages.place",
  closePage: "metawork.host.webPages.close",
};

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

/** A few turns of the event loop, for an answer's continuation to run. */
const settled = () => new Promise((resolve) => setTimeout(resolve, 20));

/**
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, which runs to gigabytes.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

/** What the client's connect command answers for `generation`. */
function connected(generation) {
  return {
    accepted: true,
    contractId: "metawork.renderer-bridge",
    contractRevision: 1,
    generation,
    error: null,
    attachmentInput: { mode: "native_paths", maxChunkBytes: "131072" },
  };
}

/** The applied change of Task 3's Run 7 the review shows. */
const change = {
  id: "change-a",
  order: "1",
  kind: "modified",
  status: "applied",
  displayPath: "a.txt",
  fromDisplayPath: null,
  beforeBytes: "1",
  afterBytes: "2",
  diffAvailable: true,
  diffComplete: true,
  redacted: false,
  outputRegistrationAdmitted: true,
};

/**
 * The whole App over an AppConnection the test drives, in generation "1",
 * with Task 3 ("Review target") open: its Run 7 records one applied change
 * the Host admits as an output. The client is connected at its bridge, as
 * a Host connection makes it. `sent` records the panel's commands; each is
 * answered by a deferred the test settles. The Task's turn has ended: only
 * then does it offer its changes for review.
 */
async function renderApp(ctx, recorded = change, response = "Changed.") {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  ctx.mock.method(
    AppConnection.prototype,
    "refresh",
    () => new Promise(() => {}),
  );
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onFileDrop: () => () => {},
  }))
    ctx.mock.method(BridgeClient.prototype, name, fn);
  let generation = "1";
  const sent = [];
  const answers = [];
  const pageEvents = new Set();
  // An answer nobody waits for any more would keep the client's timeout, and
  // with it the process, for half a minute.
  ctx.after(() => {
    for (const [, answer] of answers)
      answer.reject(new Error("The test ended"));
  });
  const bridge = {
    invoke(name, payload) {
      if (name === command.connect)
        return Promise.resolve(connected(generation));
      if (!Object.values(command).includes(name))
        return Promise.reject(new Error("Native Host bridge is unavailable"));
      sent.push([name, payload]);
      const answer = deferred();
      answers.push([name, answer]);
      return answer.promise;
    },
    on(name, consume) {
      if (name === "metawork:web-page") pageEvents.add(consume);
      return () => pageEvents.delete(consume);
    },
  };
  ctx.mock.method(BridgeClient.prototype, "bridge", () => bridge);
  // The page's events come through the bridge the window carries.
  window.zero = bridge;
  ctx.after(() => delete window.zero);

  const snapshot = structuredClone(fixture);
  const task = snapshot.tasks[0];
  task.title = "Review target";
  task.runs[0].fileChanges = { observation: "complete", changes: [recorded] };
  snapshot.capabilities.typedFileChanges = true;
  Object.assign(task, {
    signal: "idle",
    activeOperation: null,
    currentRunId: null,
    currentRunPhase: null,
  });
  Object.assign(task.runs[0], {
    phase: "completed",
    activity: null,
    terminal: { outcome: "completed", cause: null, feedback: {} },
    output: { ...task.runs[0].output, response, responseKind: "final" },
  });
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement(App),
    ),
  );
  await waitFor(() => assert.equal(connections.length, 1));
  const connection = () => connections.at(-1);
  const raise = (name, ...values) =>
    act(() => connection().callbacks[name](...values));
  const view = () => productStateFixture(snapshot, connection().scope);
  const publish = () => {
    snapshot.revision = String(BigInt(snapshot.revision) + 1n);
    return raise("onSnapshot", view(), generation);
  };
  /** A new connection generation, connected as AppConnection does it. */
  const connect = async (next) => {
    generation = next;
    await act(() => connection().client.connect());
    await raise("onGeneration", next);
    await raise("onSecurityInvalidated", "1", next);
    await publish();
    await raise("onReady", true);
    await raise("onStatus", { kind: "connected", recovered: false });
  };
  /** Opens Task 3 and answers the scope it asks for. */
  const openTask = async () => {
    const row = await waitFor(() => {
      const found = document.querySelector('.task-list [data-task-id="3"]');
      assert.ok(found, "Task 3 is listed");
      return found;
    });
    await act(async () => fireEvent.click(row));
    await waitFor(() => assert.equal(connection().scope?.taskId, "3"));
    await publish();
  };
  await connect("1");
  await openTask();
  return {
    sent,
    raise,
    connect,
    openTask,
    named: (name) => sent.filter(([sentName]) => sentName === name),
    /** The Host reports a page. */
    page: (event) =>
      act(async () => {
        for (const consume of pageEvents) consume(event);
      }),
    /** Settles the answer to a command of `name`, the latest unless said. */
    answer: (name, value, index = -1) =>
      act(async () => {
        const found = answers
          .filter(([answered]) => answered === name)
          .at(index);
        assert.ok(found, `${name} was sent`);
        found[1].resolve(value);
        await settled();
      }),
  };
}

/** Opens the review of Run 7's changes from the Task's content. */
async function openReview() {
  const opener = await waitFor(() => {
    for (const fold of document.querySelectorAll(
      '.run-process-fold[data-change-details="true"][data-expanded="false"] > button',
    ))
      fireEvent.click(fold);
    const found = [...document.querySelectorAll("button")].find(
      (button) =>
        button.textContent.includes(t("file_changes.title")) &&
        button.textContent.includes(t("file_changes.review")),
    );
    assert.ok(found, "the Run offers its changes for review");
    return found;
  });
  await act(async () => fireEvent.click(opener));
  await waitFor(() =>
    assert.ok(changedFile() !== null, "the review shows the change"),
  );
}

const changedFile = () =>
  document.querySelector('#task-panel [data-file-key="change-a"]');

/** Opens the changed file's menu and gives the item that registers it. */
async function openRegisterItem() {
  await act(async () =>
    fireEvent.contextMenu(changedFile().querySelector(".file-change-toggle"), {
      clientX: 5,
      clientY: 5,
    }),
  );
  return waitFor(() => {
    const item = [...document.querySelectorAll('[role="menuitem"]')].find(
      (entry) => entry.textContent === t("outputs.register"),
    );
    assert.ok(item, "the menu offers the file as an output");
    return item;
  });
}
const unavailable = (item) => item.hasAttribute("data-disabled");
const status = () =>
  document.querySelector("#task-panel .file-menu-status")?.textContent ?? null;

test("a reviewed change registers as an output of its Task and Run", async (ctx) => {
  const app = await renderApp(ctx);
  await openReview();
  const item = await openRegisterItem();
  await act(async () => fireEvent.click(item));
  await waitFor(() =>
    assert.equal(app.named(command.registerOutput).length, 1),
  );
  const [, payload] = app.named(command.registerOutput)[0];
  assert.deepEqual(
    { ...payload, operationId: undefined },
    {
      generation: "1",
      operationId: undefined,
      taskId: "3",
      runId: "7",
      changeId: "change-a",
    },
  );
  // While it is in flight the file takes no other action.
  assert.equal(unavailable(await openRegisterItem()), true);
  await app.answer(command.registerOutput, {
    generation: "1",
    operationId: payload.operationId,
    state: "registered",
  });
  await waitFor(() => assert.equal(status(), t("outputs.state.registered")));
});

test("a registration the Host fails says so and can be tried again", async (ctx) => {
  const app = await renderApp(ctx);
  await openReview();
  const item = await openRegisterItem();
  await act(async () => fireEvent.click(item));
  await waitFor(() =>
    assert.equal(app.named(command.registerOutput).length, 1),
  );
  const [, payload] = app.named(command.registerOutput)[0];
  await app.answer(command.registerOutput, {
    generation: "1",
    operationId: payload.operationId,
    state: "failed",
  });
  await waitFor(() => assert.equal(status(), t("outputs.state.failed")));
  assert.equal(unavailable(await openRegisterItem()), false);
});

test("a change the Host does not take as an output is not offered as one", async (ctx) => {
  const { outputRegistrationAdmitted, ...unadmitted } = change;
  assert.equal(outputRegistrationAdmitted, true);
  await renderApp(ctx, unadmitted);
  await openReview();
  await act(async () =>
    fireEvent.contextMenu(changedFile().querySelector(".file-change-toggle"), {
      clientX: 5,
      clientY: 5,
    }),
  );
  await waitFor(() =>
    assert.equal(document.querySelectorAll('[role="menuitem"]').length, 5),
  );
});

test("text selected in the conversation leaves a reviewed file its own menu", async (ctx) => {
  window.Range.prototype.getClientRects = () => [
    new window.DOMRect(10, 20, 30, 10),
  ];
  ctx.after(() => delete window.Range.prototype.getClientRects);
  await renderApp(ctx);
  await openReview();
  const message = document.querySelector(
    ".ai-conversation-viewport [data-quote-source]",
  );
  assert.ok(message !== null, "the conversation has text to quote");
  document.getSelection().selectAllChildren(message);
  const menus = () =>
    [".selection-quote-menu", ".file-menu"].map(
      (menu) => document.querySelector(menu) !== null,
    );
  const press = (element) =>
    act(async () => fireEvent.keyDown(element, { key: "F10", shiftKey: true }));
  // The key alone asks for the menu of the selection.
  await press(document.body);
  await waitFor(() => assert.deepEqual(menus(), [true, false]));
  await act(async () =>
    fireEvent.keyDown(document.activeElement, { key: "Escape" }),
  );
  await waitFor(() => assert.deepEqual(menus(), [false, false]));
  // On a file it asks for the file's, by the key and by the button.
  const toggle = changedFile().querySelector(".file-change-toggle");
  document.getSelection().selectAllChildren(message);
  await press(toggle);
  await waitFor(() => assert.deepEqual(menus(), [false, true]));
  await act(async () =>
    fireEvent.keyDown(document.activeElement, { key: "Escape" }),
  );
  await waitFor(() => assert.deepEqual(menus(), [false, false]));
  document.getSelection().selectAllChildren(message);
  await act(async () => {
    fireEvent.mouseDown(toggle, { button: 2 });
    fireEvent.contextMenu(toggle, { clientX: 15, clientY: 25 });
  });
  await waitFor(() => assert.deepEqual(menus(), [false, true]));
});

test("while the session takes no commands a reviewed file offers nothing, and does again as soon as it recovers", async (ctx) => {
  const app = await renderApp(ctx);
  await openReview();
  const open = () => changedFile().querySelector(".file-change-open");
  const toggle = () => changedFile().querySelector(".file-change-toggle");
  assert.equal(open().disabled, false);
  await app.raise("onViewSyncFailed", true);
  // The native attribute, which assistive technology reads as unavailable.
  await waitFor(() => assert.equal(open().hasAttribute("disabled"), true));
  assert.equal(toggle().hasAttribute("aria-keyshortcuts"), false);
  await act(async () => fireEvent.contextMenu(toggle()));
  assertNotShown(document.querySelector('[role="menu"]'), "a file menu");
  await app.raise("onViewSyncFailed", false);
  await waitFor(() => assert.equal(open().disabled, false));
  const item = await openRegisterItem();
  await act(async () => fireEvent.click(item));
  await waitFor(() =>
    assert.equal(app.named(command.registerOutput).length, 1),
  );
});

// Generation semantics: registering an output runs through
// useHostCommand.

test("a registration answered in a newer generation says nothing", async (ctx) => {
  const app = await renderApp(ctx);
  await openReview();
  const item = await openRegisterItem();
  await act(async () => fireEvent.click(item));
  await waitFor(() =>
    assert.equal(app.named(command.registerOutput).length, 1),
  );
  const [, payload] = app.named(command.registerOutput)[0];
  await app.connect("2");
  await app.answer(command.registerOutput, {
    generation: "1",
    operationId: payload.operationId,
    state: "registered",
  });
  // The new generation closed the review; opened again, it takes the file.
  assertNotShown(changedFile(), "the review");
  await app.openTask();
  await openReview();
  assert.equal(status(), null);
  assert.equal(unavailable(await openRegisterItem()), false);
});

test("a security invalidation drops the review and what was on its way to it", async (ctx) => {
  const app = await renderApp(ctx);
  await openReview();
  await waitFor(() => assert.equal(app.named(command.diff).length, 1));
  await app.raise("onSecurityInvalidated", "2", "1");
  await app.answer(command.diff, {
    status: "ready",
    content: "@@ -1 +1 @@\n-old\n+from before\n",
    complete: true,
    redacted: false,
  });
  assert.equal(
    document.querySelector("#task-panel").textContent.includes("from before"),
    false,
  );
  assertNotShown(changedFile(), "the review");
});

const pageTabs = () =>
  [
    ...document.querySelectorAll('#task-panel [data-task-panel-tab-id*="web"]'),
  ].map((tab) => tab.textContent);
const addressField = () =>
  document.querySelector(
    `#task-panel input[aria-label="${t("web_page.address")}"]`,
  );
const link = (name) =>
  waitFor(() => {
    const found = [...document.querySelectorAll(".task-stage a")].find(
      (candidate) => candidate.textContent === name,
    );
    assert.ok(found, `${name} is a link`);
    return found;
  });

/** jsdom lays nothing out: the page's room has a size only here. */
function layOutPage(ctx) {
  ctx.mock.method(HTMLElement.prototype, "getBoundingClientRect", function () {
    const [width, height] = this.classList.contains("web-page-area")
      ? [400, 600]
      : [0, 0];
    return {
      left: 700,
      top: 90,
      right: 700 + width,
      bottom: 90 + height,
      width,
      height,
    };
  });
}

test("a web link of the conversation opens in the panel; Ctrl and mail go to the system", async (ctx) => {
  const app = await renderApp(
    ctx,
    change,
    "[Guide](https://example.com/guide) and [mail](mailto:a@example.com)",
  );
  layOutPage(ctx);
  const guide = await link("Guide");
  await act(async () => fireEvent.click(guide, { ctrlKey: true }));
  await act(async () => fireEvent.click(await link("mail")));
  assert.deepEqual(
    app.named(command.openLink).map(([, payload]) => payload.url),
    ["https://example.com/guide", "mailto:a@example.com"],
  );
  assert.deepEqual(pageTabs(), []);
  for (const index of [0, 1])
    await app.answer(command.openLink, { outcome: "opened" }, index);

  await act(async () => fireEvent.click(guide));
  await waitFor(() => assert.equal(app.named(command.openPage).length, 1));
  const [, opened] = app.named(command.openPage)[0];
  assert.equal(opened.url, "https://example.com/guide");
  assert.equal(opened.bounds.width, 400);
  assert.deepEqual(pageTabs(), ["example.com"]);
  await app.answer(command.openPage, { outcome: "accepted" });
  await waitFor(() => assert.equal(app.named(command.placePage).length, 1));

  const page = { generation: "1", pageId: opened.pageId };
  const state = {
    ...page,
    kind: "state",
    address: "https://login.example/",
    title: "Example guide",
    loading: false,
    canGoBack: true,
    canGoForward: false,
    problem: null,
  };
  await app.page(state);
  assert.deepEqual(pageTabs(), ["Example guide"]);
  // The page's own address, whatever its title says.
  assert.equal(addressField().value, "https://login.example/");
  await app.page({ ...state, problem: "certificate" });
  assert.ok(
    document
      .querySelector(".web-page-problem")
      .textContent.includes(t("web_page.problem.certificate")),
  );

  await app.page({
    ...page,
    kind: "new_window",
    address: "https://b.example/",
  });
  assert.deepEqual(pageTabs(), ["Example guide", "b.example"]);
  // The same link again shows the page that is open at its address.
  await app.page({ ...state, address: "https://example.com/guide" });
  await act(async () => fireEvent.click(guide));
  assert.deepEqual(pageTabs(), ["Example guide", "b.example"]);

  // A new connection keeps no page and closes none of the Host's.
  await app.connect("2");
  await app.openTask();
  assert.deepEqual(pageTabs(), []);
  assert.equal(app.named(command.closePage).length, 0);
});

test("a closed tab gives up its page before the next tab asks for one", async (ctx) => {
  const app = await renderApp(ctx, change, "[Guide](https://a.example/)");
  layOutPage(ctx);
  const guide = await link("Guide");
  await act(async () => fireEvent.click(guide));
  await waitFor(() => assert.equal(app.named(command.openPage).length, 1));
  await app.answer(command.openPage, { outcome: "accepted" });
  const first = app.named(command.openPage)[0][1].pageId;
  const page = { generation: "1", pageId: first };
  await app.page({
    ...page,
    kind: "new_window",
    address: "https://b.example/",
  });
  await waitFor(() => assert.equal(app.named(command.openPage).length, 2));
  await app.answer(command.openPage, { outcome: "accepted" });
  const second = app.named(command.openPage)[1][1].pageId;
  // The Host made room by releasing the page not on show.
  await app.page({ ...page, kind: "released" });

  const from = app.sent.length;
  await act(async () =>
    fireEvent.click(
      document.querySelector(
        '#task-panel [data-active="true"] .task-panel-tab-close',
      ),
    ),
  );
  await waitFor(() => assert.equal(app.named(command.openPage).length, 3));
  assert.deepEqual(
    app.sent
      .slice(from)
      .filter(([name]) => [command.closePage, command.openPage].includes(name))
      .map(([name, payload]) => [name, payload.pageId]),
    [
      [command.closePage, second],
      [command.openPage, first],
    ],
  );
  assert.deepEqual(pageTabs(), ["a.example"]);
});

test("the panel's button opens an empty page tab in its address field", async (ctx) => {
  await renderApp(ctx);
  const press = (label) =>
    act(async () =>
      fireEvent.click(document.querySelector(`button[aria-label="${label}"]`)),
    );
  await press(t("task_panel.open"));
  await press(t("web_page.open"));
  assert.deepEqual(pageTabs(), [t("web_page.new_tab")]);
  await waitFor(() => assert.ok(document.activeElement === addressField()));
  fireEvent.change(addressField(), { target: { value: "weather today" } });
  await act(async () => fireEvent.submit(addressField().form));
  assert.equal(
    document.querySelector(".web-page-notice")?.textContent,
    t("web_page.not_address"),
  );
  assert.equal(addressField().value, "weather today");
  fireEvent.change(addressField(), { target: { value: "localhost:3000" } });
  await act(async () => fireEvent.submit(addressField().form));
  assert.ok(document.querySelector(".web-page-notice") === null);
  assert.equal(addressField().value, "http://localhost:3000/");
  // All the interface sees of a press on the page is the keyboard leaving.
  const menu = () =>
    document.querySelector('[role="menu"][data-open]') !== null;
  await press(t("composer.add"));
  await waitFor(() => assert.ok(menu()));
  await act(async () => window.dispatchEvent(new dom.window.Event("blur")));
  await waitFor(() => assert.ok(!menu()));
});
