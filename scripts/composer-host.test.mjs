import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import {
  decodedTaskFields,
  hostFixture,
} from "./test-support/host-fixture.mjs";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The Composer's commands as the whole App runs them (features/composer):
// the shown Task's model choice and the refresh of the Composer's Skill
// catalog, with the feedback each shows and the committed view each reads,
// and the continuation of an ended turn, which leaves the draft alone. The
// AppConnection never talks to a Host: the test raises its callbacks, so a
// snapshot, a new generation and each wait for a committed view happen where
// the test says. The ring of the Task's context usage is here for the same
// reason: what it shows follows the Task shown.
// The commands are answered at the client's native bridge, by command name,
// the same however the client sends them.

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
      "HTMLTextAreaElement",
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
HTMLButtonElement.prototype.getBoundingClientRect = () => ({
  x: 16,
  y: 16,
  width: 320,
  height: 44,
  top: 16,
  right: 336,
  bottom: 60,
  left: 16,
  toJSON() {
    return this;
  },
});
globalThis.CSS ??= { escape: (value) => value.replace(/["\\]/g, "\\$&") };

const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");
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
const { modelChangeTiming } = await vite.ssrLoadModule(
  "/src/features/composer/TaskComposer.tsx",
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
  selectModel: "metawork.tasks.selectModel",
  selectEffort: "metawork.tasks.setReasoningEffort",
  refreshWorkspaceCatalog: "metawork.workspaces.refreshSkillCatalog",
  archive: "metawork.tasks.archive",
  stop: "metawork.tasks.stop",
  recover: "metawork.tasks.recover",
  compact: "metawork.tasks.compact",
  sendInput: "metawork.tasks.sendInput",
  controlGoal: "metawork.tasks.controlGoal",
};
/** What drafts and files send, which only a test that asks for it answers. */
const fileCommand = {
  draftsDescribe: "metawork.drafts.describe",
  draftsRead: "metawork.drafts.read",
  draftsWrite: "metawork.drafts.write",
  beginAdd: "metawork.attachments.beginAdd",
  cancelAdd: "metawork.attachments.cancelAdd",
  release: "metawork.attachments.release",
  deleteInput: "metawork.tasks.deleteInput",
  stopInput: "metawork.tasks.stopInput",
  editInput: "metawork.tasks.editInput",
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

/**
 * Asserts presence by comparing, never by handing a jsdom element to
 * assert: a failed assert on one inspects the whole document and React's
 * fibers, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

/** How many feedback notices with `title` the page shows. */
function notices(title) {
  return [...document.querySelectorAll(".feedback-notice")].filter((notice) =>
    notice.textContent.includes(title),
  ).length;
}

/** A finished Run of the fixture's, so its Task can be compacted or edited. */
function finishedRun(overrides = {}) {
  const run = structuredClone(fixture.tasks[0].runs[0]);
  return Object.assign(run, {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: { guidance: "none", reason: null },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
    ...overrides,
  });
}

/**
 * The whole App over an AppConnection the test drives, in generation "1",
 * with Task 3 (Run task) open in the workbench. `refreshes` holds each wait
 * for a committed view, which the test ends; `sent` records the Task
 * commands the bridge was given, each answered by a deferred the test
 * settles. `setup` changes Task 3, and the snapshot, first. `files` lets
 * drafts and attachments reach the bridge too.
 */
async function renderApp(ctx, { setup = () => {}, files = false } = {}) {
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
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onFileDrop: () => () => {},
  }))
    ctx.mock.method(BridgeClient.prototype, name, fn);
  const sent = [];
  const answers = [];
  // Waits for commands to reach the bridge: each is woken as they arrive.
  const arrivals = [];
  const bridge = {
    invoke(name, payload) {
      const answered = files ? { ...command, ...fileCommand } : command;
      if (!Object.values(answered).includes(name))
        return Promise.reject(new Error("Native Host bridge is unavailable"));
      sent.push([name, payload]);
      const answer = deferred();
      answers.push([name, answer]);
      for (const arrival of [...arrivals])
        if (arrival.reached()) {
          arrivals.splice(arrivals.indexOf(arrival), 1);
          arrival.resolve();
        }
      return answer.promise;
    },
    on: () => () => {},
  };
  ctx.mock.method(BridgeClient.prototype, "bridge", () => bridge);

  const snapshot = structuredClone(fixture);
  const task = snapshot.tasks[0];
  Object.assign(task, {
    title: "Run task",
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
    inputReady: true,
    runs: [],
  });
  snapshot.workspaces[0].signals.running = 0;
  setup(task, snapshot);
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
  let generation = "1";
  const publish = () => {
    snapshot.revision = String(BigInt(snapshot.revision) + 1n);
    return raise("onSnapshot", view(), generation);
  };
  const connect = async (next) => {
    generation = next;
    await raise("onGeneration", next);
    await raise("onSecurityInvalidated", "1", next);
    await publish();
    await raise("onReady", true);
    await raise("onStatus", { kind: "connected", recovered: false });
  };
  // The connection's part that drafts and files go through.
  if (files)
    Object.assign(connection().client, {
      attachmentConnection: {
        generation: "1",
        mode: "native_paths",
        maxChunkBytes: 65536,
      },
      nextReceiveBatch: 1n,
    });
  await connect("1");
  await waitFor(() =>
    assert.ok(
      document.querySelector('.task-list [data-task-id="3"]') !== null,
      "Task 3 is listed",
    ),
  );
  fireEvent.click(document.querySelector('.task-list [data-task-id="3"]'));
  await publish();
  await act(async () => {
    for (const gate of refreshes) gate.resolve();
  });
  const named = (name) => sent.filter(([sentName]) => sentName === name);
  const latest = (name) =>
    answers.filter(([answered]) => answered === name).at(-1)[1];
  return {
    snapshot,
    task,
    refreshes,
    publish,
    connect,
    named,
    /** Resolves once the bridge has been given `count` commands of `name`. */
    sent: (name, count = 1) =>
      new Promise((resolve) => {
        const reached = () => named(name).length >= count;
        if (reached()) resolve();
        else arrivals.push({ reached, resolve });
      }),
    /** The connection reports that the security epoch is now `epoch`. */
    invalidateSecurity: (epoch) =>
      raise("onSecurityInvalidated", epoch, generation),
    /** The view scope the App last gave the connection. */
    scope: () => connection().scope,
    /** Settles the answer to the latest command of `name` with `value`. */
    answer: (name, value) =>
      act(async () => {
        latest(name).resolve(value);
        await settled();
      }),
    /** Fails the answer to the latest command of `name` with `error`. */
    fail: (name, error) =>
      act(async () => {
        latest(name).reject(error);
        await settled();
      }),
    /** Ends every wait for a committed view asked for so far. */
    viewsRead: () =>
      act(async () => {
        for (const gate of refreshes) gate.resolve();
        await settled();
      }),
  };
}

/**
 * Waits until `ready()` holds. The check is a plain boolean: a failed assert
 * on a jsdom element inspects the whole document.
 */
async function until(ready, what) {
  await waitFor(() => {
    if (!ready()) throw new Error(`still waiting: ${what}`);
  });
}

/** A few turns of the event loop, for an answer's continuation to run. */
const settled = () => new Promise((resolve) => setTimeout(resolve, 20));

/** The Composer's text box; the edit of a sent message has its own. */
const composerInput = () =>
  [...document.querySelectorAll(".ai-composer textarea")].find(
    (element) => !element.closest(".run-input-edit"),
  );

async function compact() {
  fireEvent.change(composerInput(), { target: { value: "/compact" } });
  fireEvent.click(
    await screen.findByRole("option", { name: /Compact context/ }),
  );
}

/** Opens the edit of the Task's sent message and sends `text`. */
async function edit(text) {
  fireEvent.click(await screen.findByRole("button", { name: t("input.edit") }));
  const editor = await screen.findByRole("textbox", { name: t("input.edit") });
  fireEvent.change(editor, { target: { value: text } });
  fireEvent.click(screen.getByRole("button", { name: t("run.submit") }));
}

/** Opens the shown Task's model menu and chooses `name`. */
async function chooseModel(name) {
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("combobox", { name: "Model" }));
  await user.click(await screen.findByRole("option", { name, exact: true }));
}

/** A second model of the first provider, which an open Task may switch to. */
function secondModel(task, snapshot) {
  const provider = snapshot.models.providers[0];
  provider.models.push({
    ...provider.models[0],
    id: "second-model",
    displayName: "Second model",
  });
}

const modelRefused = (reason) => ({
  accepted: false,
  taskId: "3",
  selectionRevision: null,
  reason,
});

test("a Task's model choice: a refusal reads the view before it says why; an accepted one reads the view after", async (ctx) => {
  const app = await renderApp(ctx, { setup: secondModel });
  await chooseModel("Second model");
  await waitFor(() => assert.equal(app.named(command.selectModel).length, 1));
  const [, payload] = app.named(command.selectModel)[0];
  assert.equal(payload.taskId, "3");
  await app.viewsRead();
  const before = app.refreshes.length;
  await app.answer(command.selectModel, modelRefused("task_busy"));
  assert.equal(app.refreshes.length, before + 1);
  assert.equal(notices(t("mutation.reason.task_busy")), 0);
  await app.viewsRead();
  assert.ok(notices(t("mutation.reason.task_busy")) > 0, "the refusal is told");
  await chooseModel("Second model");
  await waitFor(() => assert.equal(app.named(command.selectModel).length, 2));
  await app.viewsRead();
  const second = app.refreshes.length;
  await app.answer(command.selectModel, {
    accepted: true,
    taskId: "3",
    selectionRevision: "2",
    reason: null,
  });
  assert.equal(app.refreshes.length, second + 1);
});

const modelTrigger = () => screen.getByRole("combobox", { name: "Model" });

test("a model choice that waits for the Host says so on the button, which keeps the model that applies", async (ctx) => {
  const delay = modelChangeTiming.delayMs;
  modelChangeTiming.delayMs = 0;
  ctx.after(() => (modelChangeTiming.delayMs = delay));
  const app = await renderApp(ctx, { setup: secondModel });
  const shown = modelTrigger().textContent;
  await chooseModel("Second model");
  await waitFor(() =>
    assert.equal(modelTrigger().getAttribute("aria-busy"), "true"),
  );
  assert.equal(modelTrigger().title, t("task.model.changing"));
  assert.equal(modelTrigger().textContent, shown);
  // Nothing else can be chosen meanwhile, and the button keeps the focus.
  assert.equal(modelTrigger().disabled, false);
  await userEvent.setup({ document }).click(modelTrigger());
  assert.equal(modelTrigger().getAttribute("aria-expanded"), "false");
  assert.equal(app.named(command.selectModel).length, 1);

  await app.viewsRead();
  await app.answer(command.selectModel, modelRefused("history_busy"));
  await app.viewsRead();
  await waitFor(() =>
    assert.equal(modelTrigger().getAttribute("aria-busy"), null),
  );
  assert.equal(modelTrigger().textContent, shown);
  assert.ok(notices(t("mutation.reason.history_busy")) > 0, "told why");
});

for (const refused of hostFixture("refused-meanwhile").model)
  test(`a model that is refused with ${refused.reason} says so, as the Host writes it`, async (ctx) => {
    const app = await renderApp(ctx, { setup: secondModel });
    await chooseModel("Second model");
    await app.viewsRead();
    await app.answer(command.selectModel, refused);
    await app.viewsRead();
    const why = t(`mutation.reason.${refused.reason}`);
    await waitFor(() => assert.ok(notices(why) > 0, why));
  });

test("a file can be taken out of the draft while a model choice waits for the Host", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task, snapshot) => {
      snapshot.capabilities.attachments.enabled = true;
      task.runs = [finishedRun()];
      secondModel(task, snapshot);
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  const user = userEvent.setup({ document });
  const names = ["one.txt", "two.txt"];
  await user.click(screen.getByRole("button", { name: t("composer.add") }));
  await user.click(
    await screen.findByRole("menuitem", { name: t("attachment.add") }),
  );
  await app.sent(fileCommand.beginAdd);
  await app.answer(fileCommand.beginAdd, {
    status: "ready",
    attachments: names.map((displayName, index) => ({
      token: `${index}`.repeat(48),
      kind: "file",
      displayName,
      sizeBytes: "3",
    })),
  });
  const remove = (name) =>
    screen.queryByRole("button", { name: t("attachment.remove", { name }) });
  await until(() => names.every((name) => remove(name) !== null), "the files");

  await chooseModel("Second model");
  await app.sent(command.selectModel);
  await user.click(remove("one.txt"));
  await app.sent(fileCommand.release);
  assert.equal(app.named(fileCommand.release)[0][1].token, "0".repeat(48));
  await app.answer(fileCommand.release, { released: true });
  await until(() => remove("one.txt") === null, "the file to go");
  assert.ok(remove("two.txt") !== null, "the other file stays");
  assert.equal(app.named(command.selectModel).length, 1);
});

test("a model choice the Host answers soon shows no wait", async (ctx) => {
  const delay = modelChangeTiming.delayMs;
  modelChangeTiming.delayMs = 1_000_000;
  ctx.after(() => (modelChangeTiming.delayMs = delay));
  const app = await renderApp(ctx, { setup: secondModel });
  await chooseModel("Second model");
  await waitFor(() => assert.equal(app.named(command.selectModel).length, 1));
  assert.equal(modelTrigger().getAttribute("aria-busy"), null);
  await app.viewsRead();
  await app.answer(command.selectModel, {
    accepted: true,
    taskId: "3",
    selectionRevision: "2",
    reason: null,
  });
  await app.viewsRead();
  assert.equal(modelTrigger().getAttribute("aria-busy"), null);
});

test("a model choice whose answer is lost reads the view, then says it is unconfirmed", async (ctx) => {
  const app = await renderApp(ctx, { setup: secondModel });
  await chooseModel("Second model");
  await waitFor(() => assert.equal(app.named(command.selectModel).length, 1));
  await app.viewsRead();
  const before = app.refreshes.length;
  await app.fail(command.selectModel, new Error("lost"));
  assert.equal(app.refreshes.length, before + 1);
  const unconfirmed = t("feedback.unconfirmed", {
    operation: t("operation.execution"),
  });
  assert.equal(notices(unconfirmed), 0);
  await app.viewsRead();
  assert.ok(notices(unconfirmed) > 0, "the lost answer is told");
});

/** Opens the Composer's slash menu and asks it to refresh its Skills. */
async function refreshSkills() {
  fireEvent.change(composerInput(), { target: { value: "/" } });
  fireEvent.click(
    await screen.findByRole("button", { name: t("slash.refresh") }),
  );
}

test("the Composer's Skill catalog refresh goes once at a time; a refusal says why, a failure reads the view first", async (ctx) => {
  const app = await renderApp(ctx);
  await refreshSkills();
  fireEvent.click(screen.getByRole("button", { name: t("slash.refresh") }));
  await waitFor(() =>
    assert.equal(app.named(command.refreshWorkspaceCatalog).length, 1),
  );
  const [, payload] = app.named(command.refreshWorkspaceCatalog)[0];
  assert.equal(payload.workspaceId, app.task.workspaceId);
  const before = app.refreshes.length;
  await app.answer(command.refreshWorkspaceCatalog, {
    accepted: false,
    workspaceId: payload.workspaceId,
    reason: "workspace_unavailable",
  });
  assert.equal(app.refreshes.length, before);
  assert.ok(
    notices(t("mutation.reason.workspace_unavailable")) > 0,
    "the refusal is told",
  );
  await refreshSkills();
  await waitFor(() =>
    assert.equal(app.named(command.refreshWorkspaceCatalog).length, 2),
  );
  await app.fail(command.refreshWorkspaceCatalog, new Error("no refresh"));
  assert.equal(app.refreshes.length, before + 1);
  assert.equal(notices(t("slash.catalog_refresh_failed")), 0);
  await app.viewsRead();
  assert.ok(notices(t("slash.catalog_refresh_failed")) > 0, "failure told");
  await refreshSkills();
  await waitFor(() =>
    assert.equal(app.named(command.refreshWorkspaceCatalog).length, 3),
  );
  await app.answer(command.refreshWorkspaceCatalog, {
    accepted: true,
    workspaceId: payload.workspaceId,
    reason: null,
  });
  assert.equal(app.refreshes.length, before + 2);
});

/** Task 3 with a failed last Run the Host offers to continue. */
function failedRun(task) {
  task.runs = [
    finishedRun({
      phase: "failed",
      input: { kind: "text", text: "Try this again", redacted: false },
      terminal: { ...finishedRun().terminal, outcome: "failed" },
      recovery: { action: "continue", blocker: null },
    }),
  ];
}

test("Continue sends an ended turn's continuation by its Run and leaves the draft as it is", async (ctx) => {
  const app = await renderApp(ctx, { setup: failedRun });
  fireEvent.change(composerInput(), { target: { value: "My own words" } });
  const resume = () => screen.getByRole("button", { name: t("run.continue") });
  await until(() => !resume().disabled, "Continue can be pressed");
  fireEvent.click(resume());
  await app.sent(command.recover);
  const [[, { operationId, ...payload }]] = app.named(command.recover);
  assert.ok(operationId);
  // The Host holds the turn's request: only the turn and the message the
  // user sees go with it.
  assert.deepEqual(payload, {
    taskId: "3",
    sourceRunId: app.task.runs[0].id,
    action: "continue",
    text: t("run.continue_message"),
  });
  await app.answer(command.recover, {
    taskId: "3",
    operationId,
    outcome: "accepted",
    reason: null,
  });
  await app.viewsRead();
  assert.equal(composerInput().value, "My own words");
  // A continuation the Host no longer offers says why.
  await until(() => !resume().disabled, "Continue can be pressed again");
  fireEvent.click(resume());
  await app.sent(command.recover, 2);
  await app.answer(command.recover, {
    taskId: "3",
    operationId: app.named(command.recover)[1][1].operationId,
    outcome: "rejected",
    reason: "continue_unavailable",
  });
  await app.viewsRead();
  assert.ok(
    notices(t("mutation.reason.continue_unavailable")) > 0,
    "the refusal is told",
  );
  assert.equal(composerInput().value, "My own words");
  assert.equal(app.named(command.selectModel).length, 0);
});

/** Keeps the fixture's running Run on Task 3. */
function runningRun(task) {
  const running = fixture.tasks[0];
  Object.assign(task, {
    currentRunId: running.currentRunId,
    currentRunPhase: running.currentRunPhase,
    activeOperation: running.activeOperation,
    inputReady: running.inputReady,
    runs: structuredClone(running.runs),
  });
}

// The stop is the submission's (features/composer); the Composer shows what
// it says.

test("a stop the Host fails is told over the Composer, then reads the view", async (ctx) => {
  const app = await renderApp(ctx, { setup: runningRun });
  const stop = () => screen.getByRole("button", { name: t("task.stop") });
  await waitFor(() => assert.equal(stop().disabled, false));
  fireEvent.click(stop());
  await waitFor(() => assert.equal(app.named(command.stop).length, 1));
  assert.equal(screen.queryByText(t("run.stop_failed")), null);
  await app.fail(command.stop, new Error("refused"));
  await screen.findByText(t("run.stop_failed"));
  // The stop reads the view; it can be asked again once that is in.
  assert.equal(stop().disabled, true);
  await app.viewsRead();
  await waitFor(() => assert.equal(stop().disabled, false));
});

test("a failed stop's diagnostic is in the Task's information until the security epoch changes", async (ctx) => {
  const app = await renderApp(ctx, { setup: runningRun });
  const stop = () => screen.getByRole("button", { name: t("task.stop") });
  await until(() => !stop().disabled, "Stop can be pressed");
  fireEvent.click(stop());
  await app.sent(command.stop);
  await app.fail(command.stop, new Error("stop-wire-diagnostic"));
  await screen.findByText(t("run.stop_failed"));
  // Opens the Task's information, unless it is open.
  const information = async () => {
    if (screen.queryByText(t("task.selected_provider")) === null)
      fireEvent.click(
        screen.getByRole("button", { name: t("task.information") }),
      );
    await screen.findByText(t("task.selected_provider"));
  };
  await information();
  fireEvent.click(await screen.findByText(t("task.operation_diagnostics")));
  await screen.findByText("stop-wire-diagnostic");
  // A new security epoch withdraws what the old one's diagnostics said.
  app.snapshot.securityEpoch = "2";
  await app.invalidateSecurity("2");
  await app.publish();
  await information();
  assert.ok(
    screen.queryByText(t("task.operation_diagnostics")) === null,
    "the stop's diagnostic is still offered",
  );
  // The stop's notice stays: only the diagnostic belonged to the old epoch.
  assert.ok(screen.queryByText(t("run.stop_failed")) !== null);
});

/** The context as the Host's serializer writes it (conversation-context.fixture). */
const hostContext = JSON.parse(
  readFileSync(
    "frontend/src/contracts/__fixtures__/conversation-context.fixture",
    "utf8",
  ),
);

function usage(usedTokens, windowTokens) {
  return {
    usedTokens: String(usedTokens),
    windowTokens: String(windowTokens),
  };
}

const ring = () => document.querySelector(".context-usage");
const ringName = () => ring()?.getAttribute("aria-label") ?? null;
const ringArc = () =>
  ring().querySelector("circle:last-of-type").getAttribute("stroke-dasharray");

test("the context ring follows what the Host read of the Task shown, and is absent without a reading", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(task, snapshot) {
      task.runs = [finishedRun()];
      const other = structuredClone(task);
      Object.assign(other, { id: "4", title: "Other task" });
      other.context = { ...other.context, usage: usage(5_000, 1_000_000) };
      snapshot.tasks.push(other);
    },
  });
  const show = async (context) => {
    Object.assign(app.task.context, context);
    await app.publish();
  };
  assert.equal(ringName(), null);

  await show({ usage: usage(74_200, 200_000) });
  assert.equal(ringName(), "Context usage 37% used · 74.2K / 200K");
  assert.equal(parseFloat(ringArc()).toFixed(1), "37.1");
  assert.equal(ring().dataset.pressure, undefined);

  // The numbers show while it is hovered or focused.
  const hints = () => screen.queryAllByText("37% used · 74.2K / 200K").length;
  const user = userEvent.setup({ document });
  assert.equal(ring().tagName, "BUTTON");
  assert.equal(hints(), 0);
  await user.hover(ring());
  await until(() => hints() === 1, "the numbers over the ring");
  // Its panel says them in the hint's place.
  await user.click(ring());
  await until(
    () =>
      hints() === 1 &&
      document
        .querySelector("[role=dialog]")
        ?.textContent.includes("37% used · 74.2K / 200K"),
    "the numbers in the panel only",
  );
  await user.keyboard("{Escape}");
  await user.unhover(ring());
  ring().blur();
  await until(() => hints() === 0, "the numbers go with the panel");
  composerInput().focus();
  for (let step = 0; step < 12 && document.activeElement !== ring(); step += 1)
    await user.tab();
  assert.equal(document.activeElement === ring(), true);
  await until(() => hints() === 1, "the numbers at the keyboard's focus");

  // The Host's own bytes, under pressure; then Core compacts by itself.
  await show(hostContext);
  assert.equal(ringName(), "Context is filling up 70% used · 90 / 128");
  assert.equal(ring().dataset.pressure, "warning");
  await show({ usage: usage(30, 128), pressure: null });
  assert.equal(ringName(), "Context usage 23% used · 30 / 128");
  assert.equal(ring().dataset.pressure, undefined);

  // Another model: nothing until a turn has run on it, then its own window.
  await show({ usage: null });
  assert.equal(ringName(), null);
  await show({ usage: usage(1_200, 1_000_000) });
  assert.equal(ringName(), "Context usage 0.1% used · 1.2K / 1M");
  // More than the window: a full ring, and the numbers as they are.
  await show({ usage: usage(140, 128) });
  assert.equal(ringName(), "Context usage 109% used · 140 / 128");
  assert.equal(ringArc(), "100 100");

  fireEvent.click(document.querySelector('.task-list [data-task-id="4"]'));
  await app.publish();
  assert.equal(ringName(), "Context usage 0.5% used · 5K / 1M");

  fireEvent.click(
    [...document.querySelectorAll("button")].find(
      (button) => button.textContent.trim() === t("task.new"),
    ),
  );
  await until(() => ring() === null, "no ring over a new task's draft");
});

test("a message that was too long comes back with its files, and the Host lets go of it last", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task, snapshot) => {
      snapshot.capabilities.attachments.enabled = true;
      task.runs = [
        finishedRun({
          id: "9",
          phase: "failed",
          submission: {
            operationId: "too-long",
            receivedAtUnixMs: null,
            anchorRunId: null,
            afterOutputCount: 0,
            presentationOrder: "1",
          },
          input: {
            kind: "multimodal",
            text: "far too long",
            redacted: false,
            skill: null,
            attachments: ["one.txt", "two.txt"].map((displayName) => ({
              kind: "file",
              displayName,
              sizeBytes: "3",
              redacted: false,
              canReference: true,
            })),
          },
          refusedInput: {
            kind: "message_too_long",
            returned: true,
            replacedTurnGone: false,
            goBackTo: null,
          },
        }),
      ];
    },
  });
  const order = () =>
    [
      fileCommand.draftsWrite,
      fileCommand.beginAdd,
      fileCommand.deleteInput,
    ].map((name) => app.named(name).length);
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await until(() => composerInput().value === "far too long", "the text");
  // Nothing more until the Host has the text.
  await until(
    () => app.named(fileCommand.draftsWrite).length >= 1,
    "draftsWrite",
  );
  assert.deepEqual(order(), [1, 0, 0]);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  assert.equal(write.value.draft.attachmentsReloadRequired, true);
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await until(() => app.named(fileCommand.beginAdd).length >= 1, "beginAdd");
  assert.deepEqual(app.named(fileCommand.beginAdd)[0][1].source, {
    kind: "message_file",
    attachment: {
      kind: "messageAttachment",
      taskId: "3",
      message: { kind: "submission", operationId: "too-long" },
      index: 0,
    },
  });
  await app.answer(fileCommand.beginAdd, {
    status: "ready",
    attachments: [
      {
        token: "a".repeat(48),
        kind: "file",
        displayName: "one.txt",
        sizeBytes: "3",
      },
    ],
  });
  // The other one is not to be had any more, and the Composer says so.
  await until(() => app.named(fileCommand.beginAdd).length > 1, "beginAdd");
  assert.equal(
    app.named(fileCommand.beginAdd)[1][1].source.attachment.index,
    1,
  );
  assert.equal(app.named(fileCommand.deleteInput).length, 0);
  await app.answer(fileCommand.beginAdd, {
    status: "rejected",
    reason: "read_failed",
  });
  if (app.named(fileCommand.cancelAdd).length > 0)
    await app.answer(fileCommand.cancelAdd, {
      status: "cleaned",
      released: true,
    });
  await until(
    () => app.named(fileCommand.deleteInput).length >= 1,
    "deleteInput",
  );
  assert.deepEqual(app.named(fileCommand.deleteInput)[0][1], {
    taskId: "3",
    operationId: "too-long",
  });
  assert.equal(composerInput().value, "far too long");
  const composer = document.querySelector(".ai-composer").textContent;
  assert.ok(composer.includes("one.txt") && !composer.includes("two.txt"));
  assert.ok(
    screen.queryByText(t("attachment.error.read_failed")) !== null,
    "it says that one could not be read",
  );
});

test("an edit that can replace nothing any more comes back to the input, and the Host lets go of it last", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task) => {
      // The turn it was to replace stays, and so does its own message.
      task.runs = [
        finishedRun({
          id: "9",
          input: { kind: "text", text: "as it was", redacted: false },
        }),
      ];
      task.inputSubmissions = [
        {
          submission: {
            operationId: "edit",
            receivedAtUnixMs: null,
            presentationOrder: null,
            anchorRunId: "9",
            afterOutputCount: 0,
          },
          input: { kind: "text", text: "as it was edited", redacted: false },
          state: "failed",
          reason: "edit_continued_elsewhere",
          retryAvailable: true,
        },
      ];
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await until(
    () => composerInput().value === "as it was edited",
    "the edited text",
  );
  await until(
    () => app.named(fileCommand.draftsWrite).length >= 1,
    "draftsWrite",
  );
  // The Host's copy is the only other one until the draft is saved.
  assert.equal(app.named(fileCommand.deleteInput).length, 0);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  assert.equal(write.value.draft.text, "as it was edited");
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await until(
    () => app.named(fileCommand.deleteInput).length >= 1,
    "deleteInput",
  );
  assert.deepEqual(app.named(fileCommand.deleteInput)[0][1], {
    taskId: "3",
    operationId: "edit",
  });
  assert.equal(composerInput().value, "as it was edited");
});

test("messages whose model was not taken come back to the input in their order, and it says that nothing was sent", async (ctx) => {
  // Two of them as the Host writes them, and as the connection reads that.
  const [one, two] = decodedTaskFields({
    inputSubmissions: hostFixture("messages-returned"),
  }).inputSubmissions;
  const text = (value) => ({ kind: "text", text: value, redacted: false });
  const app = await renderApp(ctx, {
    files: true,
    setup: (task) => {
      task.runs = [finishedRun({ id: "9", input: text("before") })];
      task.inputSubmissions = [
        one,
        {
          ...one,
          submission: { ...one.submission, operationId: "file" },
          input: {
            kind: "multimodal",
            text: "with a file",
            redacted: false,
            skill: null,
            attachments: [
              {
                kind: "file",
                displayName: "one.txt",
                sizeBytes: "3",
                redacted: false,
                canReference: false,
              },
            ],
          },
        },
        two,
      ];
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await until(
    () => composerInput().value === "first\n\nsecond",
    "both texts, in their order",
  );
  // The one with a file stays in the conversation, and says why.
  assert.ok(
    screen.queryAllByText(t("mutation.reason.model_not_changed")).length > 0,
  );
  await app.sent(fileCommand.draftsWrite);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  for (const [index, operationId] of ["one", "two"].entries()) {
    await app.sent(fileCommand.deleteInput, index + 1);
    assert.deepEqual(app.named(fileCommand.deleteInput)[index][1], {
      taskId: "3",
      operationId,
    });
    await app.answer(fileCommand.deleteInput, {
      taskId: "3",
      operationId,
      deleted: true,
      reason: null,
    });
  }
  await until(
    () => notices(t("task.model.messages_returned")) === 1,
    "that nothing was sent",
  );
  assert.equal(app.named(fileCommand.deleteInput).length, 2);
});

test("an edit whose model was not taken comes back to the input, and it says that the original message stays", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task) => {
      task.runs = [
        finishedRun({
          id: "9",
          input: { kind: "text", text: "as it was", redacted: false },
        }),
      ];
      // As the Host writes it, and as the connection reads that.
      task.inputSubmissions = decodedTaskFields({
        inputSubmissions: hostFixture("messages-returned"),
      }).inputSubmissions.filter(
        ({ reason }) => reason === "edit_model_not_changed",
      );
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await until(
    () => composerInput().value === "as it was edited",
    "the edited text",
  );
  await app.sent(fileCommand.draftsWrite);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await app.sent(fileCommand.deleteInput);
  await app.answer(fileCommand.deleteInput, {
    taskId: "3",
    operationId: "edit",
    deleted: true,
    reason: null,
  });
  await until(
    () => notices(t("task.model.edit_returned")) === 1,
    "that the original message stays",
  );
});

test("why the model stays and that nothing was sent with it are both told, until another model is chosen", async (ctx) => {
  const app = await renderApp(ctx, { files: true, setup: secondModel });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await chooseModel("Second model");
  await app.sent(command.selectModel);
  await app.answer(command.selectModel, modelRefused("history_busy"));
  await app.viewsRead();
  const why = () => notices(t("mutation.reason.history_busy"));
  const nothingSent = () => notices(t("task.model.messages_returned"));
  await until(() => why() === 1, "why the model stays");
  assert.equal(nothingSent(), 0);

  app.task.inputSubmissions = [
    {
      submission: {
        operationId: "one",
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: null,
        afterOutputCount: 0,
      },
      input: { kind: "text", text: "first", redacted: false },
      state: "failed",
      reason: "model_not_changed",
      retryAvailable: true,
    },
  ];
  await app.publish();
  await until(() => composerInput().value === "first", "its text");
  await app.sent(fileCommand.draftsWrite);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await app.sent(fileCommand.deleteInput);
  await app.answer(fileCommand.deleteInput, {
    taskId: "3",
    operationId: "one",
    deleted: true,
    reason: null,
  });
  await until(() => nothingSent() === 1, "that nothing was sent");
  assert.equal(why(), 1);

  app.task.inputSubmissions = [];
  await app.publish();
  await app.viewsRead();
  await chooseModel("Second model");
  await app.sent(command.selectModel, 2);
  await until(() => nothingSent() === 0, "the old notice to go");
});

test("that nothing was sent is told again after it was dismissed and another effort was not taken", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task, snapshot) => {
      snapshot.models.providers[0].models[0].reasoningEffort = {
        efforts: ["low", "high"],
        selected: "high",
      };
      task.modelIntent = {
        modelRef: { sourceId: "metask", modelId: "fixture-model" },
        selectionRevision: "1",
        state: "committed",
      };
      task.reasoningEffort = "high";
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  const why = () => notices(t("model_picker.effort_history_busy"));
  const nothingSent = () => notices(t("task.model.messages_returned"));
  const user = userEvent.setup({ document });
  /** Chooses the low effort, which the Host does not take. */
  const refuseEffort = async (count) => {
    act(() => modelTrigger().focus());
    await user.keyboard("{ArrowDown}");
    await user.click(
      await screen.findByRole("button", { name: t("model_picker.details") }),
    );
    await user.click(await screen.findByRole("radio", { name: "Low" }));
    await app.sent(command.selectEffort, count);
    await until(() => nothingSent() === 0, "nothing of the last choice");
    await app.answer(command.selectEffort, {
      accepted: false,
      taskId: "3",
      reason: "history_busy",
    });
    await app.viewsRead();
    await until(() => why() === 1, "why the effort stays");
    await user.keyboard("{Escape}");
    await until(
      () => modelTrigger().getAttribute("aria-expanded") === "false",
      "the menu to close",
    );
  };
  /** The Host gives a message back for it, and lets go of its copy. */
  const giveBack = async (operationId, count) => {
    app.task.inputSubmissions = [
      {
        submission: {
          operationId,
          receivedAtUnixMs: null,
          presentationOrder: null,
          anchorRunId: null,
          afterOutputCount: 0,
        },
        input: { kind: "text", text: operationId, redacted: false },
        state: "failed",
        reason: "model_not_changed",
        retryAvailable: true,
      },
    ];
    const written = app.named(fileCommand.draftsWrite).length;
    await app.publish();
    await app.sent(fileCommand.draftsWrite, written + 1);
    const write = app.named(fileCommand.draftsWrite).at(-1)[1];
    await app.answer(fileCommand.draftsWrite, {
      requestId: write.requestId,
      outcome: "saved",
    });
    await app.sent(fileCommand.deleteInput, count);
    await app.answer(fileCommand.deleteInput, {
      taskId: "3",
      operationId,
      deleted: true,
      reason: null,
    });
    await until(() => nothingSent() === 1, "that nothing was sent");
    app.task.inputSubmissions = [];
    await app.publish();
    await app.viewsRead();
  };
  await refuseEffort(1);
  await giveBack("one", 1);
  fireEvent.click(
    [...document.querySelectorAll(".feedback-notice")]
      .find((notice) =>
        notice.textContent.includes(t("task.model.messages_returned")),
      )
      .querySelector(`button[aria-label="${t("feedback.dismiss")}"]`),
  );
  await until(() => nothingSent() === 0, "the dismissed notice to go");
  // The input has the focus back a frame later, and would take the next key.
  await until(
    () => document.activeElement === composerInput(),
    "the input to have the focus",
  );
  await refuseEffort(2);
  await giveBack("two", 2);
});

test("a message that was too long waits for a Skill draft to go, then comes back", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task) => {
      task.runs = [
        finishedRun({
          id: "9",
          phase: "failed",
          submission: {
            operationId: "too-long",
            receivedAtUnixMs: null,
            anchorRunId: null,
            afterOutputCount: 0,
            presentationOrder: "1",
          },
          input: { kind: "text", text: "far too long", redacted: false },
          refusedInput: {
            kind: "message_too_long",
            returned: true,
            replacedTurnGone: false,
            goBackTo: null,
          },
        }),
      ];
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: ["3"],
    projects: [],
    handoffs: [],
  });
  await app.answer(fileCommand.draftsRead, {
    requestId: app.named(fileCommand.draftsRead)[0][1].requestId,
    state: "ready",
    value: {
      draft: {
        kind: "skill",
        skillPolicyKey: null,
        skillId: "pdf",
        invocationName: "pdf",
        displayName: "PDF",
        catalogRevision: "1",
        selectionRevision: "1",
        argumentNames: [],
        argumentValues: ["the arguments"],
        maxValues: 1,
        quotes: [],
        attachmentsReloadRequired: false,
      },
    },
  });
  const remove = () =>
    screen.queryByRole("button", { name: t("slash.remove_skill") });
  await until(() => remove() !== null, "the Skill draft");
  // Arguments are no text to write before.
  assert.equal(app.named(fileCommand.draftsWrite).length, 0);
  await act(async () => fireEvent.click(remove()));
  await until(
    () => composerInput().value.startsWith("far too long"),
    "the text once the Skill is gone",
  );
});

const returnedTurnStart = (operationId) => ({
  state: "returned",
  operationId,
  revision: "2",
  projectUnreadable: false,
  referencesUnresolved: false,
  previousUnreturned: false,
  projectReason: null,
  globalReason: null,
  skillSkipped: false,
});

test("a sent message returned for a missing file marks deleteInput as returnedToDraft and keeps one notice without repeating the restore", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (_task, snapshot) => {
      snapshot.capabilities.attachments.enabled = true;
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: t("composer.add") }));
  await user.click(
    await screen.findByRole("menuitem", { name: t("attachment.add") }),
  );
  await app.sent(fileCommand.beginAdd);
  await app.answer(fileCommand.beginAdd, {
    status: "ready",
    attachments: [
      {
        token: "a".repeat(48),
        kind: "file",
        displayName: "note.txt",
        sizeBytes: "12",
      },
    ],
  });
  await until(
    () =>
      screen.queryByRole("button", {
        name: t("attachment.remove", { name: "note.txt" }),
      }) !== null,
    "the staged file",
  );
  fireEvent.change(composerInput(), { target: { value: "read this note" } });
  fireEvent.click(screen.getByRole("button", { name: t("run.submit") }));
  await app.sent(command.sendInput, 1);
  const operationId = app.named(command.sendInput)[0][1].operationId;
  await app.answer(command.sendInput, {
    taskId: "3",
    operationId,
    outcome: "accepted",
    reason: null,
  });
  await app.viewsRead();
  if (app.named(fileCommand.draftsWrite).length > 0) {
    const cleared = app.named(fileCommand.draftsWrite).at(-1)[1];
    await app.answer(fileCommand.draftsWrite, {
      requestId: cleared.requestId,
      outcome: "saved",
    });
  }

  // Host turn-start check discovers the referenced file is missing and returns the message.
  const writesBeforeReturn = app.named(fileCommand.draftsWrite).length;
  app.task.inputSubmissions = [
    {
      submission: {
        operationId,
        receivedAtUnixMs: null,
        presentationOrder: null,
        anchorRunId: null,
        afterOutputCount: 0,
      },
      input: {
        kind: "multimodal",
        text: "read this note",
        redacted: false,
        skill: null,
        attachments: [
          {
            kind: "file",
            displayName: "note.txt",
            sizeBytes: "12",
            redacted: false,
            canReference: false,
          },
        ],
      },
      state: "cancelled",
      reason: null,
      retryAvailable: false,
    },
  ];
  app.snapshot.turnStart = returnedTurnStart(operationId);
  await app.publish();

  await until(() => composerInput().value === "read this note", "its text");
  await app.sent(fileCommand.draftsWrite, writesBeforeReturn + 1);
  const write = app.named(fileCommand.draftsWrite).at(-1)[1];
  assert.equal(write.value.draft.attachmentsReloadRequired, true);
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await app.sent(fileCommand.deleteInput, 1);
  assert.deepEqual(app.named(fileCommand.deleteInput)[0][1], {
    taskId: "3",
    operationId,
    returnedToDraft: true,
  });
  const refreshesBefore = app.refreshes.length;
  await app.answer(fileCommand.deleteInput, {
    taskId: "3",
    operationId,
    deleted: true,
    reason: null,
  });
  await until(
    () => app.refreshes.length > refreshesBefore,
    "refresh after deleteInput",
  );

  // Host removes the stopped record but keeps turnStart=returned.
  app.task.inputSubmissions = [];
  await app.publish();
  await app.viewsRead();
  const missingNoticeText = t("turn_start.file_missing");
  assert.equal(screen.queryAllByText(missingNoticeText).length, 1);
  assert.equal(notices(missingNoticeText), 0);
  assert.equal(composerInput().value, "read this note");
  assert.equal(app.named(fileCommand.deleteInput).length, 1);

  // Additional snapshots do not restore the draft again or resend deleteInput.
  await app.publish();
  assert.equal(screen.queryAllByText(missingNoticeText).length, 1);
  assert.equal(composerInput().value, "read this note");
  assert.equal(app.named(fileCommand.deleteInput).length, 1);
});

test("model_not_changed return omits returnedToDraft on deleteInput", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task) => {
      task.inputSubmissions = [
        {
          submission: {
            operationId: "model-back",
            receivedAtUnixMs: null,
            presentationOrder: null,
            anchorRunId: null,
            afterOutputCount: 0,
          },
          input: { kind: "text", text: "after model", redacted: false },
          state: "failed",
          reason: "model_not_changed",
          retryAvailable: true,
        },
      ];
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await until(() => composerInput().value === "after model", "its text");
  await app.sent(fileCommand.draftsWrite);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await app.sent(fileCommand.deleteInput, 1);
  const payload = app.named(fileCommand.deleteInput)[0][1];
  assert.deepEqual(payload, { taskId: "3", operationId: "model-back" });
  assert.equal("returnedToDraft" in payload, false);
});

test("mixed batch with model_not_changed and missing-file marks returnedToDraft only on the missing-file deleteInput", async (ctx) => {
  const app = await renderApp(ctx, {
    files: true,
    setup: (task, snapshot) => {
      task.inputSubmissions = [
        {
          submission: {
            operationId: "model-back",
            receivedAtUnixMs: null,
            presentationOrder: null,
            anchorRunId: null,
            afterOutputCount: 0,
          },
          input: { kind: "text", text: "after model", redacted: false },
          state: "failed",
          reason: "model_not_changed",
          retryAvailable: true,
        },
        {
          submission: {
            operationId: "missing-file",
            receivedAtUnixMs: null,
            presentationOrder: null,
            anchorRunId: null,
            afterOutputCount: 0,
          },
          input: {
            kind: "multimodal",
            text: "with missing file",
            redacted: false,
            skill: null,
            attachments: [
              {
                kind: "file",
                displayName: "note.txt",
                sizeBytes: "12",
                redacted: false,
                canReference: false,
              },
            ],
          },
          state: "cancelled",
          reason: null,
          retryAvailable: false,
        },
      ];
      snapshot.turnStart = returnedTurnStart("missing-file");
    },
  });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks: [],
    projects: [],
    handoffs: [],
  });
  await until(
    () => composerInput().value === "after model\n\nwith missing file",
    "both returned texts",
  );
  await app.sent(fileCommand.draftsWrite, 1);
  const write = app.named(fileCommand.draftsWrite)[0][1];
  await app.answer(fileCommand.draftsWrite, {
    requestId: write.requestId,
    outcome: "saved",
  });
  await app.sent(fileCommand.deleteInput, 1);
  const firstPayload = app.named(fileCommand.deleteInput)[0][1];
  assert.deepEqual(firstPayload, { taskId: "3", operationId: "model-back" });
  assert.equal("returnedToDraft" in firstPayload, false);
  await app.answer(fileCommand.deleteInput, {
    taskId: "3",
    operationId: "model-back",
    deleted: true,
    reason: null,
  });
  await app.sent(fileCommand.deleteInput, 2);
  const secondPayload = app.named(fileCommand.deleteInput)[1][1];
  assert.deepEqual(secondPayload, {
    taskId: "3",
    operationId: "missing-file",
    returnedToDraft: true,
  });
  await app.answer(fileCommand.deleteInput, {
    taskId: "3",
    operationId: "missing-file",
    deleted: true,
    reason: null,
  });
});

/** A message that waits; one that is to replace a turn stands in no queue. */
const waitingMessage = (operationId, input, edit = false) => ({
  submission: {
    operationId,
    receivedAtUnixMs: null,
    presentationOrder: null,
    anchorRunId: null,
    afterOutputCount: 0,
  },
  input: typeof input === "string" ? textInput(input) : input,
  state: "waiting",
  reason: null,
  queue: edit
    ? null
    : { phase: "queued", insertBlocker: "no_run", insertNotice: null },
});
const textInput = (text) => ({ kind: "text", text, redacted: false });
const stoppedMessage = (record) => ({
  ...record,
  state: "cancelled",
  queue: null,
  retryAvailable: true,
});

const type = (value) =>
  act(async () => fireEvent.change(composerInput(), { target: { value } }));

/** The App with the messages of `setup` waiting for the working folder. */
async function renderReading(ctx, { setup, tasks = [] }) {
  const app = await renderApp(ctx, { files: true, setup });
  await app.answer(fileCommand.draftsDescribe, {
    available: true,
    store: "1".repeat(32),
    tasks,
    projects: [],
    handoffs: [],
  });
  const cancelButton = () =>
    document.querySelector(".turn-start-reading button");
  /** Shows that `operationId` waits for the folder. */
  const reads = async (operationId) => {
    app.snapshot.turnStart = {
      ...returnedTurnStart(operationId),
      state: "reading",
    };
    await app.publish();
    await until(cancelButton, "its cancel");
  };
  /** What the Host says of the stop, with what the next view then shows. */
  const stopped = async (operationId, reason, records) => {
    app.snapshot.turnStart = null;
    app.task.inputSubmissions = records;
    await app.answer(fileCommand.stopInput, {
      taskId: "3",
      operationId,
      stopped: reason === null,
      reason,
    });
    await app.publish();
    await app.viewsRead();
  };
  /** The Host records each draft and lets go of each copy it is asked to. */
  const recorded = async (writes, deletes) => {
    await app.sent(fileCommand.draftsWrite, writes);
    const { requestId } = app.named(fileCommand.draftsWrite).at(-1)[1];
    await app.answer(fileCommand.draftsWrite, { requestId, outcome: "saved" });
    await app.sent(fileCommand.deleteInput, deletes);
    const { operationId } = app.named(fileCommand.deleteInput).at(-1)[1];
    await app.answer(fileCommand.deleteInput, {
      taskId: "3",
      operationId,
      deleted: true,
      reason: null,
    });
    await app.viewsRead();
  };
  return { ...app, cancelButton, reads, stopped, recorded };
}

const quotes = [{ source: "assistant", text: "use port 3000" }];
const editor = () => screen.queryByRole("textbox", { name: t("input.edit") });
const send = () => act(async () => fireEvent.submit(editor().closest("form")));

/** The App once the Host took an edit of Task 3's only turn. `sending` happens
 * before its answer comes. */
async function renderEdited(ctx, sending = async () => {}) {
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.runs = [
        finishedRun({
          id: "9",
          editAdmitted: true,
          input: { ...textInput("as it was"), quotes },
        }),
      ];
    },
  });
  await type("a draft of its own");
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: t("input.edit") }));
  fireEvent.change(editor(), { target: { value: "with a key: secret" } });
  await send();
  const operationId = app.named(fileCommand.editInput)[0][1].operationId;
  // The Host shows the message with what it must not show taken out.
  const waiting = waitingMessage(
    operationId,
    { ...textInput("with a key: [redacted]"), redacted: true, quotes },
    true,
  );
  await sending(app);
  app.task.inputSubmissions = [waiting];
  await app.answer(fileCommand.editInput, {
    taskId: "3",
    operationId,
    outcome: "accepted",
    reason: null,
  });
  await app.publish();
  await app.viewsRead();
  await until(() => editor() === null, "the editor is closed");
  return { app, waiting, operationId };
}

for (const late of [false, true])
  test(`what an edit said is forgotten once a credential was recognized ${late ? "before its answer" : "in between"}`, async (ctx) => {
    const recognize = async (app) => {
      await app.invalidateSecurity("7");
      app.snapshot.securityEpoch = "7";
      await app.publish();
    };
    const { app, waiting } = await renderEdited(
      ctx,
      late ? recognize : undefined,
    );
    if (!late) await recognize(app);
    app.task.inputSubmissions = [stoppedMessage(waiting)];
    await app.publish();
    await app.viewsRead();
    await screen.findByText("with a key: [redacted]");
    assert.ok(editor() === null);
  });

test("an edit stopped before it begins goes back to its editor as it was written, its record stays with the Host until it is sent again, and the draft is left alone", async (ctx) => {
  const { app, waiting, operationId } = await renderEdited(ctx);
  await app.reads(operationId);
  const writes = app.named(fileCommand.draftsWrite).length;
  fireEvent.click(app.cancelButton());
  await app.sent(fileCommand.stopInput);
  await app.stopped(operationId, null, [stoppedMessage(waiting)]);
  await until(() => editor() !== null, "the editor is open again");
  assert.equal(editor().value, "with a key: secret");
  assert.equal(
    within(editor().closest("form")).getAllByRole("listitem").length,
    1,
  );
  assert.equal(composerInput().value, "a draft of its own");
  assert.equal(app.named(fileCommand.draftsWrite).length, writes);
  assert.equal(document.querySelectorAll(".feedback-notice").length, 0);
  // Shown in one place, and kept by the Host all the same.
  assert.equal(screen.queryAllByText("with a key: [redacted]").length, 0);
  assert.equal(app.named(fileCommand.deleteInput).length, 0);

  await send();
  await app.sent(fileCommand.editInput, 2);
  const again = app.named(fileCommand.editInput)[1][1];
  assert.equal(again.runId, "9");
  assert.deepEqual(again.input, {
    kind: "text",
    text: "with a key: secret",
    quotes,
  });
  assert.equal(app.named(fileCommand.deleteInput).length, 0);
  await app.answer(fileCommand.editInput, {
    taskId: "3",
    operationId: again.operationId,
    outcome: "accepted",
    reason: null,
  });
  await app.viewsRead();
  await app.sent(fileCommand.deleteInput);
  assert.deepEqual(app.named(fileCommand.deleteInput)[0][1], {
    taskId: "3",
    operationId,
  });
});

test("a message is stopped once however often it is asked, and what came too late to stop it is told", async (ctx) => {
  const message = waitingMessage("late", "go on");
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.inputSubmissions = [message];
    },
  });
  await app.reads("late");
  fireEvent.click(app.cancelButton());
  fireEvent.click(app.cancelButton());
  await app.sent(fileCommand.stopInput);
  assert.equal(app.named(fileCommand.stopInput).length, 1);
  await app.answer(fileCommand.stopInput, {
    taskId: "3",
    operationId: "late",
    stopped: false,
    reason: "not_waiting",
  });
  // The view that says so is still to come.
  fireEvent.click(app.cancelButton());
  assert.equal(app.named(fileCommand.stopInput).length, 1);
  app.snapshot.turnStart = null;
  app.task.inputSubmissions = [];
  await app.publish();
  await app.viewsRead();
  await until(
    () => notices(t("queue.withdraw.not_waiting")) === 1,
    "why it did not stop",
  );
  assert.equal(composerInput().value, "");
});

test("a message that was stopped is not asked again before the view shows it", async (ctx) => {
  const message = waitingMessage("once", { kind: "retry" });
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.inputSubmissions = [message];
    },
  });
  await app.reads("once");
  fireEvent.click(app.cancelButton());
  await app.sent(fileCommand.stopInput);
  await app.answer(fileCommand.stopInput, {
    taskId: "3",
    operationId: "once",
    stopped: true,
    reason: null,
  });
  fireEvent.click(app.cancelButton());
  assert.equal(app.named(fileCommand.stopInput).length, 1);
});

test("a message something else stopped first comes back as one stopped here", async (ctx) => {
  const message = waitingMessage("first", "never mind");
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.inputSubmissions = [message];
    },
  });
  await app.reads("first");
  fireEvent.click(app.cancelButton());
  await app.sent(fileCommand.stopInput);
  await app.stopped("first", "not_waiting", [stoppedMessage(message)]);
  await until(() => composerInput().value === "never mind", "its text");
  assert.equal(notices(t("queue.withdraw.not_waiting")), 0);
});

for (const takenBack of [false, true])
  test(`a message ${takenBack ? "taken back" : "cancelled"} before the draft was read stays in the conversation, and the draft is not written over`, async (ctx) => {
    const message = waitingMessage("early", "too soon");
    const app = await renderReading(ctx, {
      tasks: ["3"],
      setup: (task, snapshot) => {
        task.inputSubmissions = [message];
        if (takenBack)
          snapshot.capabilities.taskHistoryPersistenceHealth =
            "outcome_unknown";
      },
    });
    if (takenBack)
      fireEvent.click(screen.getByRole("button", { name: t("queue.edit") }));
    else {
      await app.reads("early");
      fireEvent.click(app.cancelButton());
    }
    await app.sent(fileCommand.stopInput);
    await app.stopped("early", null, [stoppedMessage(message)]);
    await until(
      () => notices(t("turn_start.return_kept")) === 1,
      "that it was not sent",
    );
    assert.equal(app.named(fileCommand.draftsWrite).length, 0);
    assert.equal(app.named(fileCommand.deleteInput).length, 0);
    await app.answer(fileCommand.draftsRead, {
      requestId: app.named(fileCommand.draftsRead)[0][1].requestId,
      state: "ready",
      value: {
        draft: {
          kind: "text",
          text: "written before",
          quotes: [],
          attachmentsReloadRequired: false,
        },
      },
    });
    await until(() => composerInput().value === "written before", "the draft");
  });

test("a retry that is stopped says nothing: its turn offers it again", async (ctx) => {
  const retry = waitingMessage("retry", { kind: "retry" });
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.runs = [finishedRun({ id: "9" })];
      task.inputSubmissions = [retry];
    },
  });
  await app.reads("retry");
  fireEvent.click(app.cancelButton());
  await app.sent(fileCommand.stopInput);
  await app.stopped("retry", null, [
    { ...stoppedMessage(retry), retryAvailable: undefined },
  ]);
  assert.equal(document.querySelectorAll(".feedback-notice").length, 0);
  assert.equal(app.named(fileCommand.draftsWrite).length, 0);
  assert.equal(composerInput().value, "");
});

test("a round toward the goal that reads the folder first is stopped there, though it is no message", async (ctx) => {
  const [goal] = hostFixture("task-goal");
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.runs = [finishedRun({ id: "9" })];
      task.goal = goal;
    },
  });
  await app.reads("goal-9-4");
  fireEvent.click(app.cancelButton());
  await app.sent(fileCommand.stopInput);
  assert.deepEqual(app.named(fileCommand.stopInput)[0][1], {
    taskId: "3",
    operationId: "goal-9-4",
  });
  await app.stopped("goal-9-4", null, []);
  assert.equal(composerInput().value, "");
  assert.equal(app.named(fileCommand.deleteInput).length, 0);
});

test("an earlier message that is edited sets a goal as a new one does, and any other /goal cannot be sent", async (ctx) => {
  const app = await renderReading(ctx, {
    setup: (task) => {
      const input = { kind: "text", text: "/goal Sum up", redacted: false };
      task.runs = [finishedRun({ id: "9", input, editAdmitted: true })];
    },
  });
  fireEvent.click(await screen.findByRole("button", { name: t("input.edit") }));
  const editor = await screen.findByRole("textbox", { name: t("input.edit") });
  const send = () => document.querySelector(".run-input-edit-send");
  for (const [text, note] of [
    ["/goal", "empty"],
    ["/goal stop", "unsupported"],
  ]) {
    fireEvent.change(editor, { target: { value: text } });
    assert.ok(send().disabled, text);
    assert.equal(
      document.querySelector(".run-input-edit-notice").textContent,
      t(`goal.note.${note}`),
    );
  }
  fireEvent.change(editor, { target: { value: "/Goal set Sum up all" } });
  fireEvent.click(send());
  await app.sent(fileCommand.editInput);
  assert.equal(
    app.named(fileCommand.editInput)[0][1].input.text,
    "/goal Sum up all",
  );
});

test("messages stopped one after the other come back in the order they were sent, before what was typed since", async (ctx) => {
  const messages = [
    waitingMessage("a", "first"),
    waitingMessage("b", "second"),
  ];
  const app = await renderReading(ctx, {
    setup: (task) => {
      task.inputSubmissions = [...messages];
    },
  });
  const values = ["first\n\ntyped", "first\n\nsecond\n\ntyped"];
  await type("typed");
  for (const [index, message] of messages.entries()) {
    const { operationId } = message.submission;
    await app.reads(operationId);
    const writes = app.named(fileCommand.draftsWrite).length;
    fireEvent.click(app.cancelButton());
    await app.sent(fileCommand.stopInput, index + 1);
    await app.stopped(operationId, null, messages.slice(index + 1));
    await app.recorded(writes + 1, index + 1);
    assert.equal(composerInput().value, values[index]);
  }
});

test("the ring opens a panel that compacts, holds it back for the reason `/compact` gives, and gives the focus back", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(task) {
      task.runs = [finishedRun()];
      task.compactBlocker = null;
      task.context = { usage: usage(74_200, 200_000), pressure: null };
    },
  });
  const user = userEvent.setup({ document });
  const panel = () => document.querySelector("[role=dialog]");
  const action = () =>
    [...panel().querySelectorAll("button")].find(
      (button) => button.textContent === t("slash.command.compact"),
    );
  const open = async () => {
    for (let step = 0; step < 12 && document.activeElement !== ring(); step++)
      await user.tab();
    assert.ok(document.activeElement === ring(), "the ring takes the focus");
    await user.keyboard("{Enter}");
    await until(() => panel() !== null, "the panel opens");
  };
  composerInput().focus();
  await open();
  assert.equal(ring().getAttribute("aria-expanded"), "true");
  assert.equal(
    document.getElementById(panel().getAttribute("aria-labelledby"))
      .textContent,
    "Context usage",
  );
  assert.equal(
    document.getElementById(panel().getAttribute("aria-describedby"))
      .textContent,
    "37% used · 74.2K / 200K",
  );
  assert.equal(action().disabled, false);

  await user.keyboard("{Escape}");
  await until(() => panel() === null, "Escape closes the panel");
  assert.ok(document.activeElement === ring(), "the ring has the focus again");
  assert.equal(app.named(command.compact).length, 0);

  // Busy, with nothing to compact yet, and unable to go on: the words
  // `/compact` has for each.
  const idle = structuredClone(app.task);
  const [run] = idle.runs;
  for (const [facts, reason] of [
    [
      {
        activeOperation: { kind: "compact", id: "5" },
        compacts: [
          {
            operationId: "5",
            afterRunId: run.id,
            conversationCoverage: "included",
            phase: "compacting",
            cause: null,
            beforeContextTokens: "0",
            afterContextTokens: "0",
            usage: {
              input: "0",
              output: "0",
              cacheRead: "0",
              cacheCreation: "0",
            },
          },
        ],
      },
      "slash.disabled_task_busy",
    ],
    [
      { runs: [{ ...run, conversationCoverage: "excluded" }] },
      "slash.disabled_no_history",
    ],
    [
      {
        continuationAvailable: false,
        continuationUnavailableReason: "checkpoint_unavailable",
      },
      "slash.disabled_unavailable",
    ],
  ]) {
    Object.assign(app.task, structuredClone({ ...idle, ...facts }));
    await app.publish();
    await open();
    assert.equal(action().disabled, true);
    assert.ok(panel().textContent.includes(t(reason)), reason);
    await user.keyboard("{Escape}");
    await until(() => panel() === null, "Escape closes the panel");
  }

  Object.assign(app.task, structuredClone(idle));
  await app.publish();
  await open();
  await user.click(action());
  await until(
    () => app.named(command.compact).length === 1,
    "the compaction is asked for",
  );
  assert.deepEqual(app.named(command.compact)[0][1], {
    taskId: "3",
    expectedBindingEpoch: app.task.binding.epoch,
  });
  await until(() => panel() === null, "the panel closes with it");
});

test("a goal shows where it stands and offers what goes with that: pause while it works or waits, continue once it stopped", async (ctx) => {
  const goals = hostFixture("task-goal");
  const app = await renderApp(ctx, {
    setup: (task) => {
      const asked = finishedRun();
      asked.input = { kind: "text", text: "/goal Sum up", redacted: false };
      const round = finishedRun({ input: { kind: "goal" } });
      round.id = String(BigInt(asked.id) + 1n);
      task.runs = [asked, round];
      task.goal = goals[0];
    },
  });
  const line = () => document.querySelector(".composer-goal");
  const button = (action) =>
    [...(line()?.querySelectorAll("button") ?? [])].find(
      (one) =>
        // No turn is under way, so none is spoken of.
        one.getAttribute("aria-label") ===
        t(action === "resume" ? "goal.resume" : `goal.${action}_now`),
    ) ?? null;
  await until(() => line() !== null, "the goal");
  assert.ok(line().textContent.includes(goals[0].objective));
  // The round reads on from the turn before it, and says nothing of itself.
  assert.equal(document.querySelectorAll(".conversation-goal-round").length, 0);
  assert.equal(document.querySelectorAll(".run-process-header").length, 1);
  // The message has the goal as its tag, and only the goal as its words.
  const message = document.querySelector('.ai-message[data-role="user"]');
  assert.equal(
    message.querySelector(".skill-message-tag").textContent,
    t("goal.label"),
  );
  assert.equal(message.querySelector(".task-input-copy").textContent, "Sum up");
  const shown = {
    active: [
      t("goal.state.active") + " · " + t("goal.minutes", { minutes: 12 }),
      "pause",
    ],
    files: [t("goal.state.files"), "pause"],
    ask: [t("goal.state.ask", { reason: "用哪个模板" }), "pause"],
    declined: [t("goal.state.declined"), "pause"],
    unfinished: [t("goal.state.unfinished"), "resume"],
    limit: [t("goal.state.limit"), "resume"],
    unconfirmed: [t("goal.state.unconfirmed"), "resume"],
    blocked: [t("goal.state.blocked", { reason: "原图太模糊" }), "resume"],
    paused: [t("goal.state.paused"), "resume"],
    restarted: [t("goal.state.restarted"), "resume"],
    done: [
      t("goal.state.done") + " · " + t("goal.took", { minutes: 12 }),
      null,
    ],
  };
  for (const goal of goals) {
    app.task.goal = goal;
    await app.publish();
    const [text, action] = goal.pausing
      ? [t("goal.pausing"), "resume"]
      : shown[goal.state];
    await until(
      () => line().querySelector(".composer-goal-status").textContent === text,
      goal.state,
    );
    assert.deepEqual(
      ["pause", "resume", "end"].filter((name) => button(name) !== null),
      action ? [action, "end"] : [],
      goal.state,
    );
  }
  // Less than a minute is not told.
  app.task.goal = { ...goals[0], elapsedMs: "59999" };
  await app.publish();
  await until(
    () =>
      line().querySelector(".composer-goal-status").textContent ===
      t("goal.state.active"),
    "no time yet",
  );
  fireEvent.click(button("pause"));
  await app.sent(command.controlGoal);
  // One answer at a time.
  assert.ok(button("end").disabled);
  await app.answer(command.controlGoal, { taskId: "3", accepted: true });
  fireEvent.click(button("end"));
  await app.answer(command.controlGoal, { taskId: "3", accepted: true });
  assert.deepEqual(
    app.named(command.controlGoal).map(([, payload]) => payload),
    [
      { taskId: "3", action: "pause" },
      { taskId: "3", action: "end" },
    ],
  );
  delete app.task.goal;
  await app.publish();
  assertNotShown(line(), "the goal");
});

test("a goal is begun from the add menu, and its tag goes without the words", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => {
      task.runs = [finishedRun()];
    },
  });
  const user = userEvent.setup({ document });
  const tag = () => document.querySelector(".composer-goal-tag");
  const type = (value) =>
    fireEvent.change(composerInput(), { target: { value } });
  type("Sum up");
  const choose = async () => {
    await user.click(screen.getByRole("button", { name: t("composer.add") }));
    await user.click(
      await screen.findByRole("menuitem", { name: t("goal.label") }),
    );
    await until(() => tag() !== null, "the tag");
  };
  await choose();
  assert.equal(composerInput().value, "Sum up");
  // An input method writes beside the tag as it does without one.
  fireEvent.compositionStart(composerInput());
  type("Sum up 合同");
  fireEvent.compositionEnd(composerInput());
  assert.equal(composerInput().value, "Sum up 合同");
  composerInput().setSelectionRange(0, 0);
  fireEvent.keyDown(composerInput(), { key: "Backspace" });
  await until(() => tag() === null, "no tag");
  assert.equal(composerInput().value, "Sum up 合同");
  await choose();
  fireEvent.click(screen.getByRole("button", { name: t("goal.remove_tag") }));
  await until(() => tag() === null, "no tag");
  await choose();
  assert.equal(
    document.getElementById(composerInput().getAttribute("aria-describedby"))
      .textContent,
    t("goal.label"),
  );
  // Words that begin as a command does are the goal's own.
  type("Set up a meeting");
  fireEvent.keyDown(composerInput(), { key: "Enter" });
  await app.sent(command.sendInput);
  assert.equal(
    app.named(command.sendInput)[0][1].input.text,
    "/goal Set up a meeting",
  );
});

test("editing the goal pauses it and puts its words back, where nothing is being written", async (ctx) => {
  const goals = hostFixture("task-goal");
  const app = await renderApp(ctx, {
    setup: (task) => {
      task.runs = [finishedRun()];
      task.goal = goals.find((goal) => goal.state === "active");
    },
  });
  const edit = () => screen.queryByRole("button", { name: t("goal.edit") });
  await until(() => edit() !== null, "edit");
  const type = (value) =>
    fireEvent.change(composerInput(), { target: { value } });
  type("Something else");
  await until(() => edit().disabled, "edit to wait");
  type("");
  await until(() => !edit().disabled, "edit");
  // Not paused, nothing is put back: it would go on meanwhile.
  fireEvent.click(edit());
  await app.sent(command.controlGoal);
  assert.equal(app.named(command.controlGoal)[0][1].action, "pause");
  assert.ok(edit().disabled, "one thing at a time");
  await app.answer(command.controlGoal, { taskId: "3", accepted: false });
  await until(() => !edit().disabled, "edit again");
  assert.equal(composerInput().value, "");
  // What was written before the answer came is not written over.
  fireEvent.click(edit());
  await app.sent(command.controlGoal, 2);
  type("Meanwhile");
  await app.answer(command.controlGoal, { taskId: "3", accepted: true });
  await app.publish();
  assert.equal(composerInput().value, "Meanwhile");
  type("");
  await until(() => !edit().disabled, "edit");
  fireEvent.click(edit());
  await app.sent(command.controlGoal, 3);
  await app.answer(command.controlGoal, { taskId: "3", accepted: true });
  await until(
    () => composerInput().value === app.task.goal.objective,
    "the goal's words",
  );
  assert.ok(document.querySelector(".composer-goal-tag") !== null);
  assert.ok(document.activeElement === composerInput(), "the input has focus");
  // One that stands still is not paused again.
  type("");
  fireEvent.click(screen.getByRole("button", { name: t("goal.remove_tag") }));
  app.task.goal = goals.find((goal) => goal.state === "limit");
  await app.publish();
  await until(() => !edit().disabled, "edit");
  fireEvent.click(edit());
  await until(
    () => composerInput().value === app.task.goal.objective,
    "the goal's words",
  );
  assert.equal(app.named(command.controlGoal).length, 3);
});

test("Stop is there while the end of a goal's turn is judged, and is answered at once", async (ctx) => {
  const goalIn = (state) =>
    hostFixture("task-goal").find((goal) => goal.state === state);
  const app = await renderApp(ctx, {
    setup: (task) => {
      task.runs = [finishedRun()];
      task.goal = goalIn("active");
    },
  });
  const stop = () => document.querySelector(".composer-stop");
  await until(() => stop() !== null, "Stop");
  fireEvent.click(stop());
  await app.sent(command.stop);
  await app.answer(command.stop, { taskId: "3", stopRequested: true });
  await app.viewsRead();
  // Nothing more is awaited: the goal's line says that it stopped.
  await until(() => !stop().disabled, "Stop can be pressed again");
  app.task.goal = goalIn("files");
  await app.publish();
  await until(() => stop() === null, "no Stop");
});

test("continue takes up a last turn that did not finish as its own card does, and is not there where nothing can", async (ctx) => {
  const goal = {
    ...hostFixture("task-goal").find((one) => one.state === "paused"),
    resumable: false,
  };
  const app = await renderApp(ctx, {
    setup: (task) => {
      const run = finishedRun();
      run.recovery = { action: "continue", blocker: null };
      task.runs = [run];
      task.goal = goal;
    },
  });
  const button = () =>
    [...document.querySelectorAll(".composer-goal button")].find(
      (one) => one.getAttribute("aria-label") === t("goal.resume"),
    ) ?? null;
  await until(() => button() !== null, "continue");
  const run = app.task.runs[0];
  fireEvent.click(button());
  await app.sent(command.recover);
  const [, payload] = app.named(command.recover)[0];
  assert.equal(payload.sourceRunId, run.id);
  assert.equal(payload.action, "continue");
  assert.equal(payload.text, t("run.continue_message"));
  assert.equal(app.named(command.controlGoal).length, 0);
  app.task.runs[0].recovery = { action: null, blocker: "request_unavailable" };
  await app.publish();
  await until(() => button() === null, "no continue");
});

test("/goal in the Composer sets a goal, does what its buttons do, or says why nothing was sent", async (ctx) => {
  const goalIn = (state) =>
    hostFixture("task-goal").find((goal) => goal.state === state);
  const active = goalIn("active");
  const stopped = goalIn("limit");
  const app = await renderApp(ctx, {
    setup: (task) => {
      task.runs = [finishedRun()];
    },
  });
  const type = (value) =>
    fireEvent.change(composerInput(), { target: { value } });
  const send = () => fireEvent.keyDown(composerInput(), { key: "Enter" });
  const says = (note) =>
    until(
      () =>
        [...document.querySelectorAll(".composer-attachment-notice")].some(
          (notice) => notice.textContent === t(`goal.note.${note}`),
        ),
      note,
    );
  // The menu puts the command in the draft; the goal is still to be written.
  type("/go");
  fireEvent.click(await screen.findByRole("option", { name: /Set a goal/ }));
  const tag = () => document.querySelector(".composer-goal-tag");
  assert.ok(tag() !== null, "the goal's tag");
  assert.equal(composerInput().value, "");
  assert.equal(composerInput().placeholder, t("goal.placeholder"));
  send();
  for (const [text, note] of [
    ["/goal stop", "none"],
    ["/goal resume", "none"],
    ["/goal status", "unsupported"],
    [`/goal ${"x".repeat(4001)}`, "too_long"],
  ]) {
    type(text);
    send();
    await says(note);
    // Written whole beside the tag, the command is there once.
    assert.equal(composerInput().value, text.slice("/goal ".length));
  }
  app.task.goal = active;
  await app.publish();
  type("/goal run");
  send();
  await says("active");
  app.task.goal = { ...stopped, resumable: false };
  await app.publish();
  type("/goal  run");
  send();
  await says("unfinished");
  for (const [state, text, note] of [
    ["ask", "/goal   run", "waiting"],
    ["done", "/goal    run", "none"],
  ]) {
    app.task.goal = goalIn(state);
    await app.publish();
    type(text);
    send();
    await says(note);
  }
  assert.equal(app.named(command.controlGoal).length, 0);

  app.task.goal = stopped;
  await app.publish();
  type(" /goal RESUME ");
  send();
  await app.sent(command.controlGoal);
  // Something else happened first: the draft stays.
  await app.answer(command.controlGoal, { taskId: "3", accepted: false });
  await says("failed");
  send();
  await app.answer(command.controlGoal, { taskId: "3", accepted: true });
  await until(() => composerInput().value === "", "the draft to go");
  type("/goal clear");
  send();
  await app.sent(command.controlGoal, 3);
  // What was written before the answer came is not what was sent.
  type("Next question");
  assert.deepEqual(app.named(command.controlGoal)[2][1], {
    taskId: "3",
    action: "end",
  });
  await app.answer(command.controlGoal, { taskId: "3", accepted: true });
  assert.equal(composerInput().value, "Next question");
  assert.equal(app.named(command.sendInput).length, 0);

  type("/Goal set Sum up every file");
  send();
  await app.sent(command.sendInput);
  assert.deepEqual(app.named(command.sendInput)[0][1].input, {
    kind: "text",
    text: "/goal Sum up every file",
  });
});
