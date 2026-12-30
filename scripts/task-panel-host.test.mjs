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
  openFilePage: "metawork.host.webPages.openFile",
  actOnPage: "metawork.host.webPages.act",
  closePage: "metawork.host.webPages.close",
  preview: "metawork.files.preview",
  describe: "metawork.files.describe",
  listDirectory: "metawork.files.listDirectory",
  fileAction: "metawork.files.action",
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
 * answered by a deferred the test settles, or at once by `answering`. The
 * Task's turn has ended, as only
 * then it offers its changes for review; with no `response` it still works.
 */
async function renderApp(
  ctx,
  recorded = change,
  response = "Changed.",
  outputs = null,
  links = [],
  answering = {},
) {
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
      if (answering[name]) return Promise.resolve(answering[name](payload));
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
  task.runs[0].fileReferences = { links, linksComplete: true };
  snapshot.capabilities.typedFileChanges = true;
  if (outputs) {
    snapshot.capabilities.typedOutputs = true;
    task.runs[0].outputs = outputs;
    task.conversationOutputs = outputs.map((output) => ({
      ...output,
      runId: task.runs[0].id,
    }));
  }
  if (response !== null) {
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
  }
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
    /** The next snapshot, with what `edit` makes of the last one. */
    update: (edit) => {
      edit(snapshot);
      return publish();
    },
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
const fileLink = (name) =>
  waitFor(() => {
    const found = [
      ...document.querySelectorAll(".task-stage button, .task-stage a"),
    ].find((candidate) => candidate.textContent.trim() === name);
    assert.ok(found, `${name} is a link to a file`);
    return found;
  });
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
    file: null,
    incomplete: false,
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

/** The delivered HTML file, as the Host lists it. */
const page = {
  id: "03".repeat(16),
  displayPath: "site/report.html",
  kind: "file",
  anchor: null,
  sizeBytes: "42",
  contentVersion: "1",
  redacted: false,
  updated: false,
  open: "browser",
};
const htmlTabs = () =>
  [
    ...document.querySelectorAll("#task-panel button[data-task-panel-tab-id]"),
  ].map((tab) => tab.textContent.trim());
const pageFile = () => document.querySelector("#task-panel .web-page-file");

/** The App with the outputs list open and its one file described. */
async function renderOutputs(ctx, output = page, previewable = true) {
  const app = await renderApp(
    ctx,
    change,
    `See [the report](${output.displayPath}).`,
    [output],
  );
  layOutPage(ctx);
  await act(async () =>
    fireEvent.click(
      document.querySelector(`button[aria-label="${t("task_panel.open")}"]`),
    ),
  );
  await waitFor(() => assert.ok(app.named(command.describe).length > 0));
  for (const index of app.named(command.describe).keys())
    await app.answer(
      command.describe,
      {
        state: "ready",
        file: { kind: "file", sizeBytes: "42", previewable },
      },
      index,
    );
  const row = () =>
    waitFor(() => {
      const found = document.querySelector(
        "#task-panel button.run-output-file",
      );
      assert.ok(found, "the file can be opened");
      return found;
    });
  return { app, row };
}

test("an HTML output opens as the web page it is, by its identity, and its tab follows it to the web", async (ctx) => {
  const { app, row } = await renderOutputs(ctx);
  await act(async () => fireEvent.click(await row()));
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 1));
  const [, request] = app.named(command.openFilePage)[0];
  assert.deepEqual(request.target, {
    kind: "workspace",
    taskId: "3",
    workspaceId: "1",
    workspaceEpoch: "1",
    path: "site/report.html",
  });
  assert.equal(request.bounds.width, 400);
  assert.equal("url" in request, false);
  // Nothing reads the source to show the page.
  assert.equal(app.named(command.preview).length, 0);
  assert.equal(
    document.querySelector("#task-panel .task-panel-preview-modes") !== null,
    false,
  );
  await app.answer(command.openFilePage, {
    generation: "1",
    operationId: request.operationId,
    state: "opened",
  });
  await waitFor(() => assert.equal(app.named(command.placePage).length, 1));
  const state = {
    generation: "1",
    pageId: request.pageId,
    kind: "state",
    address: null,
    file: "site/report.html",
    incomplete: false,
    title: "",
    loading: false,
    canGoBack: false,
    canGoForward: false,
    problem: null,
  };
  await app.page(state);
  assert.equal(pageFile()?.tagName, "SPAN");
  assert.equal(pageFile()?.textContent, "report.html");
  assert.equal(pageFile()?.title, "site/report.html");
  assert.equal(addressField() !== null, false);
  assert.ok(htmlTabs().includes("report.html"));

  // The system browser gets the file by its identity, not an address.
  await act(async () =>
    fireEvent.click(
      document.querySelector(
        `#task-panel button[aria-label="${t("web_page.open_in_browser")}"]`,
      ),
    ),
  );
  assert.equal(app.named(command.openLink).length, 0);
  const [, opened] = app.named(command.fileAction)[0];
  assert.equal(opened.action, "open");
  assert.equal(opened.target.path, "site/report.html");

  // On the web the page goes by its address and no longer by the file.
  await app.page({
    ...state,
    address: "https://example.com/login",
    file: null,
    title: "Sign in",
  });
  assert.equal(pageFile() !== null, false);
  assert.equal(addressField()?.value, "https://example.com/login");
  assert.equal(addressField()?.readOnly, false);
  assert.ok(htmlTabs().includes("Sign in"));
  assert.ok(!htmlTabs().includes("report.html"));

  // The link in the reply names the same file: the same tab, read again.
  await act(async () => fireEvent.click(await fileLink("the report")));
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 2));
  assert.equal(app.named(command.openFilePage)[1][1].pageId, request.pageId);
  assert.equal(pageFile()?.textContent, "report.html");
  assert.equal(addressField() !== null, false);

  // A window the page asks for on another file is that file's own tab.
  await app.answer(command.openFilePage, {
    generation: "1",
    operationId: app.named(command.openFilePage)[1][1].operationId,
    state: "opened",
  });
  await app.page({
    generation: "1",
    pageId: request.pageId,
    kind: "file_window",
    file: "site/other.html",
  });
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 3));
  const [, other] = app.named(command.openFilePage)[2];
  assert.equal(other.target.path, "site/other.html");
  assert.notEqual(other.pageId, request.pageId);
  // Closing a file's tab closes its page.
  await act(async () =>
    fireEvent.click(
      document.querySelector(
        '#task-panel [data-active="true"] .task-panel-tab-close',
      ),
    ),
  );
  assert.deepEqual(
    app.named(command.closePage).map(([, payload]) => payload.pageId),
    [other.pageId],
  );
  // A window it asks for on the web is a web tab.
  await app.page({
    generation: "1",
    pageId: request.pageId,
    kind: "new_window",
    address: "https://b.example/",
  });
  await waitFor(() => assert.equal(app.named(command.openPage).length, 1));
  assert.equal(app.named(command.openPage)[0][1].url, "https://b.example/");
});

test("an HTML file handed over while the turn still works opens as its page, from a card below what the turn does", async (ctx) => {
  const app = await renderApp(ctx, change, null, [page]);
  layOutPage(ctx);
  const conversation = document.querySelector(".run-reading-flow");
  await waitFor(() => assert.ok(app.named(command.describe).length > 0));
  await app.answer(command.describe, {
    state: "ready",
    file: { kind: "file", sizeBytes: "42", previewable: true },
  });
  const card = await waitFor(() => {
    const found = conversation.querySelector("[data-output-id] button");
    assert.ok(found, "the card opens the file");
    return found;
  });
  const line = conversation.querySelector(".run-stage, .run-process-group");
  assert.ok(line, "the turn says what it does");
  assert.ok(
    line.compareDocumentPosition(card) &
      window.Node.DOCUMENT_POSITION_FOLLOWING,
  );
  await act(async () => fireEvent.click(card));
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 1));
  assert.equal(
    app.named(command.openFilePage)[0][1].target.path,
    "site/report.html",
  );
  assert.ok(htmlTabs().includes("report.html"));
});

test("a file's page that asked for a file beside it says that it is incomplete, until it is not", async (ctx) => {
  const { app, row } = await renderOutputs(ctx);
  await act(async () => fireEvent.click(await row()));
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 1));
  const [, request] = app.named(command.openFilePage)[0];
  await app.answer(command.openFilePage, {
    generation: "1",
    operationId: request.operationId,
    state: "opened",
  });
  const state = {
    generation: "1",
    pageId: request.pageId,
    kind: "state",
    address: null,
    file: "site/report.html",
    incomplete: false,
    title: "",
    loading: false,
    canGoBack: false,
    canGoForward: false,
    problem: null,
  };
  const said = () =>
    document.querySelector("#task-panel .web-page-notice")?.textContent ?? null;
  await app.page(state);
  assert.equal(said(), null);
  await app.page({ ...state, incomplete: true });
  assert.equal(said(), t("web_page.incomplete"));
  // What the user just asked for and did not get comes first.
  await app.page({
    generation: "1",
    pageId: request.pageId,
    kind: "download_refused",
  });
  assert.equal(said(), t("web_page.download_refused"));
  await app.page({ ...state, incomplete: true, loading: true });
  assert.equal(said(), t("web_page.incomplete"));
  // Loaded again and complete, or gone to the web: nothing stays.
  await app.page(state);
  assert.equal(said(), null);
  await app.page({ ...state, incomplete: true });
  await app.page({ ...state, address: "https://example.com/", file: null });
  assert.equal(said(), null);
});

test("the source of an HTML output is read without opening its page", async (ctx) => {
  const { app, row } = await renderOutputs(ctx);
  await row();
  await act(async () =>
    fireEvent.click(document.querySelector("#task-panel .run-output-more")),
  );
  async function chooseMenuItem(label) {
    const item = await waitFor(() => {
      const found = [...document.querySelectorAll('[role="menuitem"]')].find(
        (entry) => entry.textContent === t(label),
      );
      assert.ok(found);
      return found;
    });
    await act(async () => fireEvent.click(item));
  }
  async function chooseTabMenuItem(label) {
    const tab = document.querySelector(
      '#task-panel [role="tab"][aria-selected="true"]',
    );
    await act(async () =>
      fireEvent.contextMenu(tab, { clientX: 5, clientY: 5 }),
    );
    await chooseMenuItem(label);
  }
  await chooseMenuItem("outputs.view_source");
  await waitFor(() => assert.equal(app.named(command.preview).length, 1));
  assert.equal(
    document.querySelector("#task-panel .task-panel-preview-modes") !== null,
    false,
  );
  assert.equal(app.named(command.openFilePage).length, 0);
  // Asked for, the page opens; back at the source, the page stays as it is
  // and the source is read again.
  await chooseTabMenuItem("web_page.view");
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 1));
  const [, request] = app.named(command.openFilePage)[0];
  await app.answer(command.openFilePage, {
    generation: "1",
    operationId: request.operationId,
    state: "opened",
  });
  await chooseTabMenuItem("outputs.view_source");
  await waitFor(() => assert.equal(app.named(command.preview).length, 2));
  assert.ok(pageFile() === null);
  assert.deepEqual(app.named(command.placePage).at(-1)[1].bounds, null);
  await chooseTabMenuItem("web_page.view");
  assert.equal(pageFile()?.textContent, "report.html");
  assert.equal(app.named(command.openFilePage).length, 1);
  assert.equal(app.named(command.closePage).length, 0);
});

/** The App with a delivered PDF open in its page, and what the page reports. */
async function openPdf(ctx) {
  const { app, row } = await renderOutputs(
    ctx,
    { ...page, displayPath: "papers/季报.PDF", open: "default_app" },
    false,
  );
  await act(async () => fireEvent.click(await row()));
  await waitFor(() => assert.equal(app.named(command.openFilePage).length, 1));
  const [, request] = app.named(command.openFilePage)[0];
  assert.equal(request.target.path, "papers/季报.PDF");
  // Its bytes never come to the interface.
  assert.equal(app.named(command.preview).length, 0);
  await app.answer(command.openFilePage, {
    generation: "1",
    operationId: request.operationId,
    state: "opened",
  });
  const state = {
    generation: "1",
    pageId: request.pageId,
    kind: "state",
    address: null,
    file: "papers/季报.PDF",
    incomplete: false,
    title: "",
    loading: false,
    canGoBack: false,
    canGoForward: false,
    problem: null,
  };
  await app.page(state);
  const control = (label) =>
    document.querySelector(`#task-panel button[aria-label="${t(label)}"]`);
  /** The items of the PDF tab's own menu. */
  const tabMenu = async () => {
    await act(async () =>
      fireEvent.contextMenu(
        document.querySelector(
          '#task-panel [role="tab"][aria-selected="true"]',
        ),
        { clientX: 5, clientY: 5 },
      ),
    );
    return waitFor(() => {
      const found = [...document.querySelectorAll('[role="menuitem"]')];
      assert.ok(found.length > 0, "the tab has a menu");
      return found;
    });
  };
  return { app, request, state, control, tabMenu };
}

test("a PDF opens in a page, goes to the default app, and has no source", async (ctx) => {
  const { app, request, state, control, tabMenu } = await openPdf(ctx);
  assert.equal(pageFile()?.textContent, "季报.PDF");
  assert.equal(pageFile()?.title, "papers/季报.PDF");
  assert.ok(htmlTabs().includes("季报.PDF"));

  const said = () =>
    document.querySelector("#task-panel .web-page-notice")?.textContent ?? null;
  const refused = {
    generation: "1",
    pageId: request.pageId,
    kind: "download_refused",
  };
  assert.ok(control("web_page.open_in_browser") === null);
  await act(async () => fireEvent.click(control("outputs.open")));
  const [, opened] = app.named(command.fileAction)[0];
  assert.equal(opened.action, "open");
  assert.equal(opened.target.path, "papers/季报.PDF");
  await app.answer(command.fileAction, {
    generation: "1",
    operationId: opened.operationId,
    state: "open_unsupported",
  });
  assert.equal(said(), t("outputs.state.open_unsupported"));
  await app.page({ ...state, loading: true });
  await app.page(state);

  // The tab's menu keeps the file's own actions, and offers no source.
  const items = (await tabMenu()).map((item) => item.textContent);
  assert.ok(items.includes(t("outputs.save")));
  assert.ok(!items.includes(t("outputs.view_source")));
  assert.ok(!items.includes(t("web_page.view")));

  // A link in it leads to the web, in the same tab: the browser's from there.
  await app.page({
    ...state,
    address: "https://example.com/",
    file: null,
    canGoBack: true,
  });
  assert.ok(control("outputs.open") === null);
  await act(async () => fireEvent.click(control("web_page.open_in_browser")));
  assert.equal(app.named(command.openLink).length, 1);
  await app.page(refused);
  assert.equal(said(), t("web_page.download_refused"));
  await app.page({ ...state, loading: true });
  await app.page(state);
  assert.equal(said(), null);
  // A document uses no files beside it, whatever a link in it asked for.
  await app.page({ ...state, incomplete: true });
  assert.equal(said(), null);
  // The save the page itself offers is refused after the user chose where to.
  await app.page(refused);
  assert.equal(said(), t("web_page.pdf.not_saved"));

  const problem = () =>
    document.querySelector("#task-panel .web-page-problem p")?.textContent;
  for (const [reason, message] of [
    ["network", "web_page.pdf.failed"],
    ["other", "web_page.pdf.failed"],
    ["ended", "web_page.pdf.ended"],
  ]) {
    await app.page({ ...state, problem: reason });
    assert.equal(problem(), t(message));
  }
  // Closing the tab closes the page, and the Host stops serving the file.
  await act(async () =>
    fireEvent.click(
      document.querySelector(
        '#task-panel [data-active="true"] .task-panel-tab-close',
      ),
    ),
  );
  assert.deepEqual(
    app.named(command.closePage).map(([, payload]) => payload.pageId),
    [request.pageId],
  );
});

test("on macOS, which opens no file in its default app, a PDF's page offers the folder instead", async (ctx) => {
  Object.defineProperty(navigator, "platform", {
    configurable: true,
    value: "MacIntel",
  });
  ctx.after(() => delete navigator.platform);
  const { app, state, control, tabMenu } = await openPdf(ctx);
  const actions = () =>
    app
      .named(command.fileAction)
      .map(([, { action, target }]) => [action, target.path]);
  assert.ok(control("outputs.open") === null);
  assert.ok(control("web_page.open_in_browser") === null);
  const picture = (element) => element.querySelector("svg").innerHTML;
  const toolbarPicture = picture(control("outputs.reveal"));
  await act(async () => fireEvent.click(control("outputs.reveal")));
  assert.deepEqual(actions(), [["reveal", "papers/季报.PDF"]]);
  await app.answer(command.fileAction, {
    generation: "1",
    operationId: app.named(command.fileAction)[0][1].operationId,
    state: "revealed",
  });
  assert.ok(document.querySelector("#task-panel .web-page-notice") === null);

  // Where the page would be, the button beside the reason does the same.
  await app.page({ ...state, problem: "other" });
  const [again, folder, ...more] = document.querySelectorAll(
    "#task-panel .web-page-problem-actions button",
  );
  assert.equal(more.length, 0);
  assert.equal(again.textContent, t("web_page.retry"));
  assert.equal(folder.textContent, t("outputs.reveal"));
  await act(async () => fireEvent.click(folder));
  assert.deepEqual(actions().at(-1), ["reveal", "papers/季报.PDF"]);
  assert.equal(actions().length, 2);

  // The tab's menu stays as every file's, down to the picture.
  await app.page(state);
  const items = await tabMenu();
  assert.ok(items.some((item) => item.textContent === t("outputs.open")));
  assert.equal(
    toolbarPicture,
    picture(items.find((item) => item.textContent === t("outputs.reveal"))),
  );
  // On the web the page is the browser's, as on Windows.
  await app.page({ ...state, address: "https://example.com/", file: null });
  assert.ok(control("outputs.reveal") === null);
  assert.ok(control("web_page.open_in_browser") !== null);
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

/** Three files of the Workspace, and what the reply calls them. */
const namedFiles = {
  "index.html": "index.html",
  "demo.mp4": "demo.mp4",
  "docs/报告#2 100%25.md": "报告#2 100%25.md",
};
const changedPath = "docs/报告#2 100%25.md";
const delivered = Object.keys(namedFiles).map((displayPath, index) => ({
  ...page,
  id: `0${index + 4}`.repeat(16),
  displayPath,
  kind: displayPath === "demo.mp4" ? "video" : "file",
  open: displayPath === "index.html" ? "browser" : "default_app",
}));

/** The App whose reply names the three, and a file outside the Workspace. */
async function renderNamedFiles(ctx) {
  const link = (displayPath, path, index) => ({
    id: `file-3-1-1-${index}`,
    title: displayPath,
    displayPath,
    path,
  });
  const app = await renderApp(
    ctx,
    { ...change, displayPath: changedPath },
    "See `index.html`, demo.mp4, `报告#2 100%25.md` and 外部.md.",
    delivered,
    [
      ...Object.entries(namedFiles).map(([path, name], index) =>
        link(name, path, index),
      ),
      link("外部.md", "", 9),
    ],
    {
      [command.preview]: () => ({
        state: "missing",
        content: "",
        truncated: false,
        redacted: false,
      }),
      [command.openFilePage]: ({ operationId }) => ({
        generation: "1",
        operationId,
        state: "opened",
      }),
      [command.describe]: () => ({
        state: "ready",
        file: { kind: "file", sizeBytes: "42", previewable: true },
      }),
      [command.listDirectory]: ({ path }) => ({
        state: "ready",
        entries: path
          ? [{ name: namedFiles[changedPath], kind: "file" }]
          : [
              { name: "docs", kind: "directory" },
              { name: "demo.mp4", kind: "file" },
              { name: "index.html", kind: "file" },
            ],
        truncated: false,
        redacted: false,
      }),
    },
  );
  layOutPage(ctx);
  return app;
}

const click = (element) => act(async () => fireEvent.click(element));
const shownElement = (selector, what) =>
  waitFor(() => {
    const found = document.querySelector(selector);
    assert.ok(found, `${what} is shown`);
    return found;
  });
/** Each place a file is opened from, and how. */
const openers = {
  async reply(path) {
    await click(await fileLink(namedFiles[path]));
  },
  async outputs(path) {
    await click(await shownElement(".run-outputs-link", "the link to outputs"));
    const { id } = delivered.find((output) => output.displayPath === path);
    await click(
      await shownElement(
        `#task-panel [data-output-id="${id}"] button.run-output-file`,
        "the output's row",
      ),
    );
  },
  async tree(path) {
    const item = (name) => `[role="treeitem"][data-path="${name}"]`;
    if (!document.querySelector(item("docs"))) {
      if (!document.querySelector(`#task-panel[aria-hidden="false"]`))
        await click(
          document.querySelector(
            `button[aria-label="${t("task_panel.open")}"]`,
          ),
        );
      await click(
        document.querySelector(
          `button[aria-label="${t("task_panel.show_file_tree")}"]`,
        ),
      );
      await click(await shownElement(item("docs"), "the folder"));
    }
    await click(await shownElement(item(path), "the file"));
  },
  async review(path) {
    if (path !== changedPath) return;
    await openReview();
    await click(
      await shownElement("#task-panel .file-change-open", "the file"),
    );
  },
};
/** The files that have a tab, in its order, by the names on the tabs. */
const fileTabs = () =>
  [
    ...document.querySelectorAll(
      '#task-panel [role="tab"][data-task-panel-tab-id*="workspace"]',
    ),
  ].map((tab) => tab.textContent.trim());
/** What the Host was asked to read for a tab. */
const tabReads = (app) =>
  [...app.named(command.preview), ...app.named(command.openFilePage)]
    .map(([, { target }]) => target)
    .filter(({ kind }) => kind === "workspace");

for (const order of [
  ["reply", "outputs", "tree", "review"],
  ["review", "tree", "outputs", "reply"],
])
  test(`a file has one tab wherever it is opened from: ${order.join(", ")}`, async (ctx) => {
    const app = await renderNamedFiles(ctx);
    for (const place of order)
      for (const path of Object.keys(namedFiles)) {
        const before = tabReads(app).length;
        await openers[place](path);
        if (place === "review" && path !== changedPath) continue;
        await waitFor(() =>
          assert.equal(
            document.querySelector(
              '#task-panel [role="tab"][aria-selected="true"]',
            )?.textContent,
            namedFiles[path],
            `${path} from ${place}`,
          ),
        );
        await waitFor(() => assert.equal(tabReads(app).length, before + 1));
      }
    assert.deepEqual(
      fileTabs().toSorted(),
      Object.values(namedFiles).toSorted(),
    );
    // Whatever opened it, the Host is asked for the file at its path.
    const asked = new Set(
      tabReads(app).map((target) => JSON.stringify(target)),
    );
    assert.deepEqual(
      [...asked].map((target) => JSON.parse(target).path).toSorted(),
      Object.keys(namedFiles).toSorted(),
    );
    // What lies outside the Workspace is text.
    assert.ok(
      ![...document.querySelectorAll(".task-stage button")].some(
        (button) => button.textContent === "外部.md",
      ),
    );
  });

test("a file's tab stays while the Task's Session closes, and goes with the Workspace", async (ctx) => {
  const app = await renderNamedFiles(ctx);
  const name = namedFiles[changedPath];
  await openers.reply(changedPath);
  await waitFor(() => assert.deepEqual(fileTabs(), [name]));
  // An idle Session is let go the same way: its Task and files stay.
  await app.update((snapshot) => {
    snapshot.tasks[0].lifecycle = "closing";
  });
  assert.deepEqual(fileTabs(), [name]);
  const reads = tabReads(app).length;
  await openers.reply(changedPath);
  await waitFor(() => assert.equal(tabReads(app).length, reads + 1));

  await app.update((snapshot) => {
    snapshot.tasks[0].lifecycle = "open";
    snapshot.workspaces[0].authorization = "removing";
  });
  assert.deepEqual(fileTabs(), []);
  const gone = await fileLinkSpan(name);
  assert.equal(gone.getAttribute("aria-disabled"), "true");
  assert.equal(
    document.getElementById(gone.getAttribute("aria-describedby")).textContent,
    `${t("file_preview.link_unavailable.workspace_unavailable")} ${name}`,
  );
  await app.update((snapshot) => {
    snapshot.workspaces[0].authorization = "available";
  });
  await openers.reply(changedPath);
  await waitFor(() => assert.deepEqual(fileTabs(), [name]));
});
const fileLinkSpan = (name) =>
  waitFor(() => {
    const found = [
      ...document.querySelectorAll('.task-stage span[role="link"]'),
    ].find((candidate) => candidate.textContent === name);
    assert.ok(found, `${name} says why it does not open`);
    return found;
  });
