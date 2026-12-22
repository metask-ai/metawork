import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The Run's commands as the whole App runs them (features/tasks): the resend
// and the discard of a failed message, the resend and the delete of a stopped
// one, the edit of a message already sent, the continuation of an ended turn,
// the restart of the execution process, the retry of a Session close, and the
// compaction, with the feedback each shows and the committed view each reads.
// The AppConnection never talks to a Host: the test raises its callbacks, so
// a snapshot, a new generation and each wait for a committed view happen
// where the test says. The Host commands are answered at the client's native
// bridge, by command name, the same however the client sends them; the
// receipt read of a lost resend goes through `fetchSnapshot`, which the test
// answers.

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

const { act, cleanup, fireEvent, render, screen, waitFor } =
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
  retryInput: "metawork.tasks.retryInput",
  discardInputRetry: "metawork.tasks.discardInputRetry",
  editInput: "metawork.tasks.editInput",
  retrySessionClose: "metawork.tasks.retrySessionClose",
  compact: "metawork.tasks.compact",
  recover: "metawork.tasks.recover",
  deleteInput: "metawork.tasks.deleteInput",
  restartExecution: "metawork.execution.restart",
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

/** A message the user stopped before it started, its copy kept. */
function stoppedInput(operationId = "stopped-1") {
  return {
    ...failedInput(operationId),
    input: { kind: "text", text: "Stopped before it ran", redacted: false },
    state: "cancelled",
    reason: null,
    queue: null,
  };
}

/** A message the Host did not run and offers to send again. */
function failedInput(operationId = "original-1") {
  return {
    submission: {
      operationId,
      receivedAtUnixMs: null,
      presentationOrder: null,
      anchorRunId: null,
      afterOutputCount: 0,
    },
    input: { kind: "text", text: "Send this again", redacted: false },
    state: "failed",
    reason: "binding_unavailable",
    retryAvailable: true,
  };
}

/**
 * The whole App over an AppConnection the test drives, in generation "1",
 * with Task 3 (Run task) open in the workbench. `refreshes` holds each wait
 * for a committed view, which the test ends; `sent` records the Task
 * commands the bridge was given, each answered by a deferred the test
 * settles. `setup` changes Task 3 first. `receipts` answers the receipt
 * read of a lost resend: whether the Host saw it.
 */
async function renderApp(ctx, { setup = () => {}, receipts = () => false }) {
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
  const receiptReads = [];
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    receiptReads.push(scope);
    return {
      ...productStateFixture(snapshot, scope),
      receipts: scope.receipts.map((receipt) => ({
        ...receipt,
        observed: receipts(receipt),
      })),
    };
  });
  const sent = [];
  const answers = [];
  const bridge = {
    invoke(name, payload) {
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
    receiptReads,
    publish,
    connect,
    named,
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

const refused = (taskId, operationId, reason) => ({
  taskId,
  operationId,
  outcome: "rejected",
  reason,
});
const accepted = (taskId, operationId) => ({
  taskId,
  operationId,
  outcome: "accepted",
  reason: null,
});

test("a failed message's resend goes once at a time; a refusal says why, then the view is read", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.inputSubmissions = [failedInput()]),
  });
  const before = app.refreshes.length;
  const resend = await screen.findByRole("button", {
    name: t("input.retry_original"),
  });
  fireEvent.click(resend);
  fireEvent.click(resend);
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 1));
  const [, payload] = app.named(command.retryInput)[0];
  assert.equal(payload.taskId, "3");
  assert.equal(payload.originalOperationId, "original-1");
  await app.answer(
    command.retryInput,
    refused("3", payload.operationId, "task_busy"),
  );
  assert.equal(notices(t("mutation.reason.task_busy")), 1);
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  fireEvent.click(resend);
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 2));
  await app.answer(
    command.retryInput,
    accepted("3", app.named(command.retryInput)[1][1].operationId),
  );
  assert.equal(app.refreshes.length, before + 2);
});

test("a resend whose answer is lost asks for its receipt: seen says nothing, unseen says it is unconfirmed", async (ctx) => {
  let seen = true;
  const app = await renderApp(ctx, {
    setup: (task) => (task.inputSubmissions = [failedInput()]),
    receipts: () => seen,
  });
  const resend = await screen.findByRole("button", {
    name: t("input.retry_original"),
  });
  fireEvent.click(resend);
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 1));
  await app.fail(command.retryInput, new Error("lost"));
  const [read] = app.receiptReads;
  assert.deepEqual(read.receipts, [
    {
      taskId: "3",
      operationId: app.named(command.retryInput)[0][1].operationId,
    },
  ]);
  assert.equal(notices(t("feedback.unconfirmed")), 0);
  await app.viewsRead();
  seen = false;
  fireEvent.click(resend);
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 2));
  await app.fail(command.retryInput, new Error("lost"));
  assert.equal(app.receiptReads.length, 2);
  assert.equal(notices(t("feedback.unconfirmed")), 1);
});

test("discarding a failed message's resend reads the view; a lost answer says it is unconfirmed", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.inputSubmissions = [failedInput()]),
  });
  const before = app.refreshes.length;
  const discard = await screen.findByRole("button", {
    name: t("input.discard_retry"),
  });
  fireEvent.click(discard);
  fireEvent.click(discard);
  await waitFor(() =>
    assert.equal(app.named(command.discardInputRetry).length, 1),
  );
  assert.deepEqual(app.named(command.discardInputRetry)[0][1], {
    taskId: "3",
    originalOperationId: "original-1",
  });
  await app.answer(command.discardInputRetry, { discarded: true });
  assert.equal(notices(t("feedback.unconfirmed")), 0);
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  fireEvent.click(discard);
  await waitFor(() =>
    assert.equal(app.named(command.discardInputRetry).length, 2),
  );
  await app.fail(command.discardInputRetry, new Error("lost"));
  // A lost discard asks for no receipt.
  assert.equal(app.receiptReads.length, 0);
  assert.equal(notices(t("feedback.unconfirmed")), 1);
  assert.equal(app.refreshes.length, before + 2);
});

/** Task 3 with an editable sent message and two messages queued behind it. */
function editableTask(task) {
  task.runs = [finishedRun({ editAdmitted: true })];
  task.inputSubmissions = ["Queued first", "Queued second"].map(
    (text, index) => ({
      ...failedInput(`queued-${index}`),
      input: { kind: "text", text, redacted: false },
      state: "waiting",
      reason: null,
      retryAvailable: undefined,
    }),
  );
}

test("an edit leaves the draft as it is: a refused one says why, an accepted one brings nothing back", async (ctx) => {
  const app = await renderApp(ctx, { setup: editableTask });
  const runId = app.task.runs[0].id;
  await edit("Edited request");
  await waitFor(() => assert.equal(app.named(command.editInput).length, 1));
  const [, first] = app.named(command.editInput)[0];
  assert.deepEqual(
    { taskId: first.taskId, runId: first.runId, input: first.input },
    {
      taskId: "3",
      runId,
      input: { kind: "text", text: "Edited request" },
    },
  );
  await app.answer(
    command.editInput,
    refused("3", first.operationId, "task_busy"),
  );
  assert.equal(notices(t("mutation.reason.task_busy")), 1);
  assert.equal(composerInput().value, "");
  // A refused edit keeps its editor open.
  assert.ok(
    screen.queryByRole("textbox", { name: t("input.edit") }) !== null,
    "the editor is closed",
  );
  await app.viewsRead();
  fireEvent.click(screen.getByRole("button", { name: t("run.submit") }));
  await waitFor(() => assert.equal(app.named(command.editInput).length, 2));
  await app.answer(
    command.editInput,
    accepted("3", app.named(command.editInput)[1][1].operationId),
  );
  // The messages queued behind it stay in the conversation as stopped,
  // each with its own resend: none of them goes back to the draft.
  assert.equal(composerInput().value, "");
  // The editor closes once the view the edit waits for is read.
  assert.ok(
    screen.queryByRole("textbox", { name: t("input.edit") }) !== null,
    "the editor closed before the view was read",
  );
  await app.viewsRead();
  assertNotShown(
    screen.queryByRole("textbox", { name: t("input.edit") }),
    "the editor",
  );
});

test("a stopped message resends from its kept copy or is deleted; each reads the view, a lost delete is unconfirmed", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.inputSubmissions = [stoppedInput()]),
  });
  const before = app.refreshes.length;
  assertNotShown(
    screen.queryByRole("button", { name: t("input.retry_original") }),
    "a failed message's resend",
  );
  fireEvent.click(
    await screen.findByRole("button", { name: t("input.resend") }),
  );
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 1));
  const [, resend] = app.named(command.retryInput)[0];
  assert.equal(resend.taskId, "3");
  assert.equal(resend.originalOperationId, "stopped-1");
  await app.answer(command.retryInput, accepted("3", resend.operationId));
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  const remove = screen.getByRole("button", { name: t("input.delete") });
  fireEvent.click(remove);
  fireEvent.click(remove);
  await waitFor(() => assert.equal(app.named(command.deleteInput).length, 1));
  assert.deepEqual(app.named(command.deleteInput)[0][1], {
    taskId: "3",
    operationId: "stopped-1",
  });
  await app.answer(command.deleteInput, {
    taskId: "3",
    operationId: "stopped-1",
    deleted: false,
    reason: "not_stopped",
  });
  assert.equal(notices(t("feedback.unconfirmed")), 0);
  assert.equal(app.refreshes.length, before + 2);
  await app.viewsRead();
  fireEvent.click(remove);
  await waitFor(() => assert.equal(app.named(command.deleteInput).length, 2));
  await app.fail(command.deleteInput, new Error("lost"));
  // A lost delete asks for no receipt.
  assert.equal(app.receiptReads.length, 0);
  assert.equal(notices(t("feedback.unconfirmed")), 1);
  assert.equal(app.refreshes.length, before + 3);
});

/** Task 3 with a failed last Run the Host offers to continue. */
function continuableTask(task) {
  task.runs = [
    finishedRun({
      phase: "failed",
      terminal: { ...finishedRun().terminal, outcome: "failed" },
      recovery: { action: "continue", blocker: null },
    }),
  ];
}

test("Continue goes once at a time; a refusal says why, a lost answer is unconfirmed, each reads the view", async (ctx) => {
  const app = await renderApp(ctx, { setup: continuableTask });
  const runId = app.task.runs[0].id;
  const before = app.refreshes.length;
  const resume = await screen.findByRole("button", { name: t("run.continue") });
  fireEvent.click(resume);
  fireEvent.click(resume);
  await waitFor(() => assert.equal(app.named(command.recover).length, 1));
  const [, payload] = app.named(command.recover)[0];
  assert.deepEqual(
    {
      taskId: payload.taskId,
      sourceRunId: payload.sourceRunId,
      action: payload.action,
      text: payload.text,
    },
    {
      taskId: "3",
      sourceRunId: runId,
      action: "continue",
      text: t("run.continue_message"),
    },
  );
  await app.answer(
    command.recover,
    refused("3", payload.operationId, "continue_unavailable"),
  );
  assert.equal(notices(t("mutation.reason.continue_unavailable")), 1);
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  fireEvent.click(resume);
  await waitFor(() => assert.equal(app.named(command.recover).length, 2));
  const lost = app.named(command.recover)[1][1].operationId;
  await app.fail(command.recover, new Error("lost"));
  // A lost answer is read back by this operation's receipt, as a lost
  // resend is; unobserved, it stays unconfirmed and nothing is sent again.
  await waitFor(() => assert.equal(app.receiptReads.length, 1));
  assert.deepEqual(app.receiptReads[0].receipts, [
    { taskId: "3", operationId: lost },
  ]);
  assert.equal(notices(t("feedback.unconfirmed")), 1);
  assert.equal(app.named(command.recover).length, 2);
  assert.equal(app.refreshes.length, before + 2);
  await app.viewsRead();
  // Asking again names the same operation until the Host answers for it.
  fireEvent.click(resume);
  await waitFor(() => assert.equal(app.named(command.recover).length, 3));
  assert.equal(app.named(command.recover)[2][1].operationId, lost);
  await app.answer(command.recover, accepted("3", lost));
  assert.equal(app.refreshes.length, before + 3);
  assert.equal(composerInput().value, "");
});

/** Task 3 whose last turn was lost with its process, starts paused. */
function lostTask(task, snapshot) {
  snapshot.execution = { availability: "paused", restartAvailable: true };
  task.runs = [
    finishedRun({
      phase: "interrupted",
      terminal: {
        ...finishedRun().terminal,
        outcome: "interrupted",
        cause: "session_close",
        executionLoss: "resource_exhaustion",
      },
    }),
  ];
}

test("Restart lets the execution process start again and continues nothing; shutting down is told", async (ctx) => {
  const app = await renderApp(ctx, { setup: lostTask });
  assert.ok(
    (await screen.findByText(t("run.execution_loss.resource_exhaustion"))) !==
      null,
  );
  const before = app.refreshes.length;
  const restart = screen.getByRole("button", {
    name: t("run.restart_execution"),
  });
  fireEvent.click(restart);
  fireEvent.click(restart);
  await waitFor(() =>
    assert.equal(app.named(command.restartExecution).length, 1),
  );
  assert.deepEqual(app.named(command.restartExecution)[0][1], {});
  await app.answer(command.restartExecution, { outcome: "shutting_down" });
  assert.equal(notices(t("execution.restart_shutting_down")), 1);
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  fireEvent.click(restart);
  await waitFor(() =>
    assert.equal(app.named(command.restartExecution).length, 2),
  );
  await app.answer(command.restartExecution, { outcome: "resumed" });
  assert.equal(app.refreshes.length, before + 2);
  // Nothing was continued: no Task command went with it.
  assert.equal(app.named(command.recover).length, 0);
  assert.equal(notices(t("feedback.unconfirmed")), 0);
});

test("an edit whose answer is lost says it is unconfirmed and leaves the draft", async (ctx) => {
  const app = await renderApp(ctx, { setup: editableTask });
  const before = app.refreshes.length;
  await edit("Edited request");
  await waitFor(() => assert.equal(app.named(command.editInput).length, 1));
  await app.fail(command.editInput, new Error("lost"));
  assert.equal(notices(t("feedback.unconfirmed")), 1);
  assert.equal(composerInput().value, "");
  assert.equal(app.refreshes.length, before + 1);
});

test("a Session close retry: a refusal says the session could not close, a lost answer is unconfirmed, each reads the view", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.sessionCloseRetryAvailable = true),
  });
  const before = app.refreshes.length;
  const retry = await screen.findByRole("button", {
    name: t("input.retry_session_close"),
  });
  fireEvent.click(retry);
  fireEvent.click(retry);
  await waitFor(() =>
    assert.equal(app.named(command.retrySessionClose).length, 1),
  );
  assert.deepEqual(app.named(command.retrySessionClose)[0][1], {
    taskId: "3",
    expectedBindingEpoch: app.task.binding.epoch,
  });
  await app.answer(command.retrySessionClose, { accepted: false });
  assert.equal(notices(t("input.session_close_failed")), 1);
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  fireEvent.click(retry);
  await waitFor(() =>
    assert.equal(app.named(command.retrySessionClose).length, 2),
  );
  await app.fail(command.retrySessionClose, new Error("lost"));
  assert.equal(notices(t("feedback.unconfirmed")), 1);
  assert.equal(app.refreshes.length, before + 2);
});

test("a compaction the Host refuses reads the view before it says why; one that cannot start says so after the view", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(task) {
      task.runs = [finishedRun()];
      task.compactBlocker = null;
    },
  });
  await compact();
  await waitFor(() => assert.equal(app.named(command.compact).length, 1));
  await app.viewsRead();
  const before = app.refreshes.length;
  assert.deepEqual(app.named(command.compact)[0][1], {
    taskId: "3",
    expectedBindingEpoch: app.task.binding.epoch,
  });
  await app.answer(command.compact, {
    accepted: false,
    taskId: "3",
    operationId: null,
    reason: "task_busy",
  });
  assert.equal(app.refreshes.length, before + 1);
  assert.equal(notices(t("mutation.reason.task_busy")), 0);
  await app.viewsRead();
  assert.ok(notices(t("mutation.reason.task_busy")) > 0, "the refusal is told");
  await compact();
  await waitFor(() => assert.equal(app.named(command.compact).length, 2));
  await app.viewsRead();
  const second = app.refreshes.length;
  await app.fail(command.compact, new Error("no start"));
  assert.equal(app.refreshes.length, second + 1);
  assert.equal(notices(t("compact.start_failed")), 0);
  await app.viewsRead();
  assert.ok(notices(t("compact.start_failed")) > 0, "the failure is told");
  await compact();
  await waitFor(() => assert.equal(app.named(command.compact).length, 3));
  await app.viewsRead();
  const third = app.refreshes.length;
  await app.answer(command.compact, {
    accepted: true,
    taskId: "3",
    operationId: "9",
    reason: null,
  });
  assert.equal(app.refreshes.length, third + 1);
});

// What a new generation does to an answer of an older one.

test("an edit accepted after a new generation began leaves the draft as it is", async (ctx) => {
  const app = await renderApp(ctx, { setup: editableTask });
  await edit("Edited request");
  await waitFor(() => assert.equal(app.named(command.editInput).length, 1));
  await app.connect("2");
  fireEvent.click(document.querySelector('.task-list [data-task-id="3"]'));
  await app.publish();
  await app.viewsRead();
  fireEvent.change(composerInput(), { target: { value: "Written meanwhile" } });
  await app.answer(
    command.editInput,
    accepted("3", app.named(command.editInput)[0][1].operationId),
  );
  await app.viewsRead();
  assert.equal(composerInput().value, "Written meanwhile");
});

// D9: an answer of an older generation ends in it. It shows nothing and
// reads no view in the new one (the new generation reset the feedback it
// began), and a lost resend asks no receipt there.

/** Connects generation "2" and reads the views it asks for. */
async function newGeneration(app) {
  await app.connect("2");
  await app.viewsRead();
  return app.refreshes.length;
}

test("a compaction answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(task) {
      task.runs = [finishedRun()];
      task.compactBlocker = null;
    },
  });
  await compact();
  await waitFor(() => assert.equal(app.named(command.compact).length, 1));
  const views = await newGeneration(app);
  await app.answer(command.compact, {
    accepted: false,
    taskId: "3",
    operationId: null,
    reason: "task_busy",
  });
  assert.equal(app.refreshes.length, views);
  assert.equal(notices(t("mutation.reason.task_busy")), 0);
});

test("a resend whose answer is lost in a newer generation asks no receipt and reads no view", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.inputSubmissions = [failedInput()]),
  });
  fireEvent.click(
    await screen.findByRole("button", { name: t("input.retry_original") }),
  );
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 1));
  const views = await newGeneration(app);
  await app.fail(command.retryInput, new Error("lost"));
  assert.equal(app.receiptReads.length, 0);
  assert.equal(app.refreshes.length, views);
  assert.equal(notices(t("feedback.unconfirmed")), 0);
});

test("a continue cut off by a new generation keeps its operation id for the next click", async (ctx) => {
  const app = await renderApp(ctx, { setup: continuableTask });
  const resume = await screen.findByRole("button", { name: t("run.continue") });
  fireEvent.click(resume);
  await waitFor(() => assert.equal(app.named(command.recover).length, 1));
  const first = app.named(command.recover)[0][1].operationId;
  // The answer arrives in a generation the request did not start in: it
  // ends there, unread, and asks no receipt.
  const views = await newGeneration(app);
  await app.fail(command.recover, new Error("lost"));
  assert.equal(app.receiptReads.length, 0);
  assert.equal(app.refreshes.length, views);
  // The new generation shows the Task again. Asking again names the same
  // operation: the Host answers it with the continuation the first one may
  // have started.
  fireEvent.click(document.querySelector('.task-list [data-task-id="3"]'));
  await app.publish();
  await app.viewsRead();
  fireEvent.click(
    await screen.findByRole("button", { name: t("run.continue") }),
  );
  await waitFor(() => assert.equal(app.named(command.recover).length, 2));
  assert.equal(app.named(command.recover)[1][1].operationId, first);
  await app.answer(command.recover, accepted("3", first));
});

test("Retry sends no message, goes once at a time, and keeps its operation until the Host answers", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => {
      continuableTask(task);
      task.runs[0].recovery = { action: "retry", blocker: null };
    },
  });
  const retry = await screen.findByRole("button", { name: t("run.retry") });
  assert.ok(screen.queryByRole("button", { name: t("run.continue") }) === null);
  fireEvent.click(retry);
  fireEvent.click(retry);
  await waitFor(() => assert.equal(app.named(command.recover).length, 1));
  const [, payload] = app.named(command.recover)[0];
  assert.deepEqual(
    {
      taskId: payload.taskId,
      sourceRunId: payload.sourceRunId,
      action: payload.action,
      text: payload.text,
    },
    {
      taskId: "3",
      sourceRunId: app.task.runs[0].id,
      action: "retry",
      text: null,
    },
  );
  await app.fail(command.recover, new Error("lost"));
  await waitFor(() => assert.equal(app.receiptReads.length, 1));
  await app.viewsRead();
  fireEvent.click(retry);
  await waitFor(() => assert.equal(app.named(command.recover).length, 2));
  assert.equal(
    app.named(command.recover)[1][1].operationId,
    payload.operationId,
  );
  await app.answer(command.recover, accepted("3", payload.operationId));
});

test("a discard answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.inputSubmissions = [failedInput()]),
  });
  fireEvent.click(
    await screen.findByRole("button", { name: t("input.discard_retry") }),
  );
  await waitFor(() =>
    assert.equal(app.named(command.discardInputRetry).length, 1),
  );
  const views = await newGeneration(app);
  await app.answer(command.discardInputRetry, { discarded: true });
  assert.equal(app.refreshes.length, views);
});

test("a Session close retry answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.sessionCloseRetryAvailable = true),
  });
  fireEvent.click(
    await screen.findByRole("button", {
      name: t("input.retry_session_close"),
    }),
  );
  await waitFor(() =>
    assert.equal(app.named(command.retrySessionClose).length, 1),
  );
  const views = await newGeneration(app);
  await app.answer(command.retrySessionClose, { accepted: false });
  assert.equal(app.refreshes.length, views);
  assert.equal(notices(t("input.session_close_failed")), 0);
});

// What the Run's move carries that no test above went through: the
// remount of TaskContent, and the Composer's earlier files.

/** Task 3 with twelve finished Runs; a page shows the last four. */
function longTask(task) {
  task.runs = Array.from({ length: 12 }, (_, index) =>
    finishedRun({
      id: String(index + 1),
      input: {
        kind: "text",
        text: `History input ${index + 1}`,
        redacted: false,
      },
    }),
  );
}

test("a new history epoch closes a message edit being written", async (ctx) => {
  const app = await renderApp(ctx, { setup: editableTask });
  fireEvent.click(await screen.findByRole("button", { name: t("input.edit") }));
  await screen.findByRole("textbox", { name: t("input.edit") });
  app.snapshot.historyEpoch = "2";
  await app.publish();
  await screen.findByRole("button", { name: t("input.edit") });
  assertNotShown(
    screen.queryByRole("textbox", { name: t("input.edit") }),
    "the edit being written",
  );
});

test("the Composer's file picker loads earlier files through the Run's history", async (ctx) => {
  const app = await renderApp(ctx, { setup: longTask });
  await screen.findByText("History input 12");
  assert.equal(app.scope().beforeRunId, null);
  fireEvent.click(screen.getByRole("button", { name: t("composer.add") }));
  fireEvent.click(
    await screen.findByRole("menuitem", {
      name: t("composer.reference_files"),
    }),
  );
  fireEvent.click(
    await screen.findByRole("button", { name: t("composer.older_files") }),
  );
  await waitFor(() => assert.ok(app.scope().beforeRunId !== null));
});
