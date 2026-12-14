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

const { act, cleanup, fireEvent, render, waitFor, within } =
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
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { useTaskPanel } = await vite.ssrLoadModule(
  "/src/features/task-panel/hooks.ts",
);
const { FileChangesView } = await vite.ssrLoadModule(
  "/src/features/task-panel/FileChangesView.tsx",
);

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
 * answered by a deferred the test settles.
 */
async function renderApp(ctx) {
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
    on: () => () => {},
  };
  ctx.mock.method(BridgeClient.prototype, "bridge", () => bridge);

  const snapshot = structuredClone(fixture);
  const task = snapshot.tasks[0];
  task.title = "Review target";
  task.runs[0].fileChanges = { observation: "complete", changes: [change] };
  snapshot.capabilities.typedFileChanges = true;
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
  await connect("1");
  const row = await waitFor(() => {
    const found = document.querySelector('.task-list [data-task-id="3"]');
    assert.ok(found, "Task 3 is listed");
    return found;
  });
  await act(async () => fireEvent.click(row));
  // The Host answers the scope the open Task asks for.
  await waitFor(() => assert.equal(connection().scope?.taskId, "3"));
  await publish();
  return {
    sent,
    raise,
    connect,
    named: (name) => sent.filter(([sentName]) => sentName === name),
    /** Settles the answer to the latest command of `name` with `value`. */
    answer: (name, value) =>
      act(async () => {
        const found = answers.filter(([answered]) => answered === name).at(-1);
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
  return waitFor(() => {
    const section = document.querySelector(
      '#task-panel [data-change-id="change-a"]',
    );
    assert.ok(section, "the review shows the change");
    return within(section);
  });
}

test("a reviewed change registers as an output of its Task and Run", async (ctx) => {
  const app = await renderApp(ctx);
  const section = await openReview();
  await act(async () =>
    fireEvent.click(
      section.getByRole("button", { name: t("outputs.register") }),
    ),
  );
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
  // While it is in flight the button waits.
  assert.equal(
    section.getByRole("button", { name: t("outputs.register") }).disabled,
    true,
  );
  await app.answer(command.registerOutput, {
    generation: "1",
    operationId: payload.operationId,
    state: "registered",
  });
  await waitFor(() =>
    assert.ok(section.getByText(t("outputs.state.registered"))),
  );
  assertNotShown(
    section.queryByRole("button", { name: t("outputs.register") }),
    "the register button",
  );
});

test("a registration the Host fails says so and can be tried again", async (ctx) => {
  const app = await renderApp(ctx);
  const section = await openReview();
  fireEvent.click(section.getByRole("button", { name: t("outputs.register") }));
  await waitFor(() =>
    assert.equal(app.named(command.registerOutput).length, 1),
  );
  const [, payload] = app.named(command.registerOutput)[0];
  await app.answer(command.registerOutput, {
    generation: "1",
    operationId: payload.operationId,
    state: "failed",
  });
  await waitFor(() => assert.ok(section.getByText(t("outputs.state.failed"))));
  assert.equal(
    section.getByRole("button", { name: t("outputs.register") }).disabled,
    false,
  );
});

// While the session cannot take a command, registering would do nothing:
// the button shows that it cannot be used (12-14 user rule, an intended
// change from main, where the button stayed enabled and the command was
// sent).

test("Add to outputs is unavailable while the session is, and available again as soon as it recovers", async (ctx) => {
  const app = await renderApp(ctx);
  const section = await openReview();
  const button = () =>
    section.getByRole("button", { name: t("outputs.register") });
  assert.equal(button().disabled, false);
  await app.raise("onViewSyncFailed", true);
  // The native attribute, which assistive technology reads as unavailable.
  await waitFor(() => assert.equal(button().hasAttribute("disabled"), true));
  fireEvent.click(button());
  await act(async () => settled());
  assert.equal(app.named(command.registerOutput).length, 0);
  assert.ok(
    section.queryByText(t("outputs.state.failed")) === null,
    "a failure is shown",
  );
  await app.raise("onViewSyncFailed", false);
  await waitFor(() => assert.equal(button().disabled, false));
  fireEvent.click(button());
  await waitFor(() =>
    assert.equal(app.named(command.registerOutput).length, 1),
  );
});

// Generation semantics (plan D9): registering an output runs through
// useHostCommand.

// The review, without the App: in it, a new generation closes the review,
// and the button's own cleanup drops the answer. Here the review stays
// mounted across the generation.

test("without a remount, a registration answered in a newer generation shows nothing and frees its button", async (ctx) => {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  let generation = "1";
  const sent = [];
  const answers = [];
  ctx.mock.method(BridgeClient.prototype, "bridge", () => ({
    invoke(name, payload) {
      if (name === command.connect)
        return Promise.resolve(connected(generation));
      sent.push([name, payload]);
      const answer = deferred();
      answers.push(answer);
      return answer.promise;
    },
    on: () => () => {},
  }));
  function Review() {
    const panel = useTaskPanel({
      snapshot: fixture,
      activeTask: null,
      activeTaskId: null,
      retainHistory() {},
    });
    return createElement(FileChangesView, {
      changes: [change],
      diffs: {},
      expandedFiles: {},
      focus: null,
      scrollTop: 0,
      onFileExpandedChange() {},
      onFocusHandled() {},
      onScrollTopChange() {},
      onLoad() {},
      onRegister: (changeId, signal) =>
        panel.registerOutput("3", "7", changeId, signal),
    });
  }
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement(
        HostProvider,
        { client: new BridgeClient() },
        createElement(Review),
      ),
    ),
  );
  await waitFor(() => assert.equal(connections.length, 1));
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  const connect = async (next) => {
    generation = next;
    await act(() => connections.at(-1).client.connect());
    await raise("onGeneration", next);
    await raise("onSecurityInvalidated", "1", next);
    await raise("onReady", true);
  };
  await connect("1");
  const button = () =>
    within(document.body).getByRole("button", {
      name: t("outputs.register"),
    });
  fireEvent.click(button());
  await waitFor(() => assert.equal(sent.length, 1));
  const [name, payload] = sent[0];
  assert.equal(name, command.registerOutput);
  await waitFor(() => assert.equal(button().disabled, true));
  await connect("2");
  await act(async () => {
    answers[0].resolve({
      generation: "1",
      operationId: payload.operationId,
      state: "registered",
    });
    await settled();
  });
  // The wait is over, and nothing is said about the older answer.
  await waitFor(() => assert.equal(button().disabled, false));
  assertNotShown(
    document.querySelector(".task-panel-change-state [role=status]"),
    "a registration state",
  );
});
