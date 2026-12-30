import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { decodeAppSnapshot } from "../frontend/src/contracts/decode-contracts.ts";
import { hostFixture } from "./test-support/host-fixture.mjs";
import {
  productStateFixture,
  productViewFixture,
} from "./test-support/product-view-fixture.mjs";

// The Run's commands as the whole App runs them (features/tasks): the resend
// and the discard of a failed message, the resend and the delete of a stopped
// one, the edit of a message already sent, the continuation of an ended turn,
// the restart of the execution process, the retry of a Session close, and the
// compaction, with the feedback each shows and the committed view each reads;
// and where the conversation stands after each way the user sends something.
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
  keepTaskUnshared: "metawork.tasks.keepUnshared",
  retryInput: "metawork.tasks.retryInput",
  discardInputRetry: "metawork.tasks.discardInputRetry",
  editInput: "metawork.tasks.editInput",
  retrySessionClose: "metawork.tasks.retrySessionClose",
  compact: "metawork.tasks.compact",
  recover: "metawork.tasks.recover",
  deleteInput: "metawork.tasks.deleteInput",
  restartExecution: "metawork.execution.restart",
  sendInput: "metawork.tasks.sendInput",
  insertInput: "metawork.tasks.insertInput",
  interruptWithInput: "metawork.tasks.interruptWithInput",
  withdrawInput: "metawork.tasks.withdrawInput",
  stopInput: "metawork.tasks.stopInput",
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

/** What is said when the answer to an operation is lost: which one it was. */
const unconfirmed = (operation) =>
  t("feedback.unconfirmed", { operation: t(`operation.${operation}`) });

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
  assert.equal(notices(unconfirmed("input_resend")), 0);
  await app.viewsRead();
  seen = false;
  fireEvent.click(resend);
  await waitFor(() => assert.equal(app.named(command.retryInput).length, 2));
  await app.fail(command.retryInput, new Error("lost"));
  assert.equal(app.receiptReads.length, 2);
  assert.equal(notices(unconfirmed("input_resend")), 1);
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
  assert.equal(notices(unconfirmed("input_discard")), 0);
  assert.equal(app.refreshes.length, before + 1);
  await app.viewsRead();
  fireEvent.click(discard);
  await waitFor(() =>
    assert.equal(app.named(command.discardInputRetry).length, 2),
  );
  await app.fail(command.discardInputRetry, new Error("lost"));
  // A lost discard asks for no receipt.
  assert.equal(app.receiptReads.length, 0);
  assert.equal(notices(unconfirmed("input_discard")), 1);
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

test("an edit refused for what others wrote keeps its text on screen, also once the message cannot be edited any more", async (ctx) => {
  const app = await renderApp(ctx, { setup: editableTask });
  await edit("Edited request");
  await waitFor(() => assert.equal(app.named(command.editInput).length, 1));
  await app.answer(
    command.editInput,
    refused(
      "3",
      app.named(command.editInput)[0][1].operationId,
      "edit_continued_elsewhere",
    ),
  );
  assert.equal(notices(t("mutation.reason.edit_continued_elsewhere")), 1);
  await app.viewsRead();
  app.task.runs[0] = { ...app.task.runs[0], editAdmitted: false };
  await app.publish();
  const editor = screen.getByRole("textbox", { name: t("input.edit") });
  assert.equal(editor.value, "Edited request");
  // To be copied, and not to be sent.
  assert.equal(editor.readOnly, true);
  assert.equal(
    screen.getByRole("button", { name: t("run.submit") }).disabled,
    true,
  );
  assert.equal(app.named(command.editInput).length, 1);
  assert.equal(composerInput().value, "");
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
  assert.equal(notices(unconfirmed("input_delete")), 0);
  assert.equal(app.refreshes.length, before + 2);
  await app.viewsRead();
  fireEvent.click(remove);
  await waitFor(() => assert.equal(app.named(command.deleteInput).length, 2));
  await app.fail(command.deleteInput, new Error("lost"));
  // A lost delete asks for no receipt.
  assert.equal(app.receiptReads.length, 0);
  assert.equal(notices(unconfirmed("input_delete")), 1);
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
  assert.equal(notices(unconfirmed("run_continue")), 1);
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
  assert.equal(notices(unconfirmed("execution_restart")), 0);
  await app.viewsRead();
  fireEvent.click(restart);
  await waitFor(() =>
    assert.equal(app.named(command.restartExecution).length, 3),
  );
  await app.fail(command.restartExecution, new Error("lost"));
  assert.equal(notices(unconfirmed("execution_restart")), 1);
});

for (const [refusal, restarts] of [
  ["shared_folder_moved", 1],
  ["shared_folder_unusable", 0],
])
  test(`${refusal}: why nothing runs is said over the conversation, with what helps`, async (ctx) => {
    const app = await renderApp(ctx, {
      setup: (task, snapshot) => {
        lostTask(task, snapshot);
        snapshot.execution.refusal = refusal;
      },
    });
    await screen.findByText(t(`run.execution_refused.${refusal}`));
    screen.getByText(t(`run.execution_refused.${refusal}_help`));
    const buttons = screen.queryAllByRole("button", {
      name: t("run.restart_execution"),
    });
    assert.equal(buttons.length, restarts);
    if (restarts === 0) return;
    fireEvent.click(buttons[0]);
    await waitFor(() =>
      assert.equal(app.named(command.restartExecution).length, 1),
    );
    await app.answer(command.restartExecution, { outcome: "resumed" });
  });

test("an edit whose answer is lost says it is unconfirmed and leaves the draft", async (ctx) => {
  const app = await renderApp(ctx, { setup: editableTask });
  const before = app.refreshes.length;
  await edit("Edited request");
  await waitFor(() => assert.equal(app.named(command.editInput).length, 1));
  await app.fail(command.editInput, new Error("lost"));
  assert.equal(notices(unconfirmed("input_edit")), 1);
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
  assert.equal(notices(unconfirmed("session_close")), 1);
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

test("a compaction with nothing to do says so by the input until the Task works again; any other says nothing there", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(task) {
      task.runs = [finishedRun()];
      task.compactBlocker = null;
    },
  });
  const told = () => notices(t("compact.no_change"));
  const record = (operationId, phase, cause = null) => ({
    operationId,
    afterRunId: app.task.runs[0].id,
    conversationCoverage: "included",
    phase,
    cause,
    beforeContextTokens: "0",
    afterContextTokens: "0",
    usage: { input: "0", output: "0", cacheRead: "0", cacheCreation: "0" },
  });
  /** Asks for a compaction and publishes it under way, then as `ended`. */
  const compactTo = async (operationId, ...ended) => {
    const asked = app.named(command.compact).length;
    await compact();
    await waitFor(() =>
      assert.equal(app.named(command.compact).length, asked + 1),
    );
    await app.answer(command.compact, {
      accepted: true,
      taskId: "3",
      operationId,
      reason: null,
    });
    app.task.compacts.push(record(operationId, "compacting"));
    app.task.activeOperation = { kind: "compact", id: operationId };
    await app.publish();
    await app.viewsRead();
    assert.equal(told(), 0);
    app.task.compacts.splice(-1, 1, record(operationId, ...ended));
    app.task.activeOperation = null;
    await app.publish();
  };
  await compactTo("1", "no_change");
  assert.equal(told(), 1);
  // It is news, not a fault: the neutral mark, and nothing in the
  // conversation.
  assert.equal(
    document.querySelector(".feedback-notice").dataset.tone,
    "notice",
  );
  const lines = () =>
    document.querySelectorAll(".conversation-compaction").length;
  assert.equal(lines(), 0);
  await app.publish();
  assert.equal(told(), 1);

  // The next one takes it away as it begins, and its own result reads in the
  // conversation.
  await compactTo("2", "compacted");
  assert.equal(told(), 0);
  assert.equal(lines(), 1);
  await compactTo("3", "failed", "agent_failure");
  assert.equal(told(), 0);
  assert.equal(lines(), 1);

  // So does any other work of the Task.
  await compactTo("4", "no_change");
  assert.equal(told(), 1);
  app.task.runs.push({
    ...structuredClone(fixture.tasks[0].runs[0]),
    id: "8",
    submission: null,
  });
  Object.assign(app.task, {
    currentRunId: "8",
    currentRunPhase: "running",
    activeOperation: { kind: "run", id: "8" },
  });
  await app.publish();
  assert.equal(told(), 0);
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

// An answer of an older generation ends in it. It shows nothing and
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
  assert.equal(notices(unconfirmed("input_resend")), 0);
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
  assert.equal(notices(unconfirmed("run_retry")), 1);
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

/**
 * Lays the conversation out as a browser does, across its remounts: a 400px
 * viewport over content `height` px high, which holds the position within it.
 */
function layOutConversation(ctx, height) {
  const tops = new WeakMap();
  const conversation = (element) =>
    element.classList.contains("ai-conversation-viewport");
  const geometry = {
    scrollHeight: { get: (element) => (conversation(element) ? height : 0) },
    clientHeight: { get: (element) => (conversation(element) ? 400 : 0) },
    scrollTop: {
      get: (element) => tops.get(element) ?? 0,
      set: (element, value) =>
        tops.set(
          element,
          conversation(element)
            ? Math.max(0, Math.min(value, height - 400))
            : value,
        ),
    },
  };
  for (const [name, { get, set }] of Object.entries(geometry))
    Object.defineProperty(HTMLElement.prototype, name, {
      configurable: true,
      get() {
        return get(this);
      },
      set(value) {
        set?.(this, value);
      },
    });
  ctx.after(() => {
    for (const name of Object.keys(geometry))
      delete HTMLElement.prototype[name];
  });
  const viewport = () => document.querySelector(".ai-conversation-viewport");
  return {
    latest: height - 400,
    top: () => viewport().scrollTop,
    /** The reader scrolls up to `top` and stops there. */
    scrollUp(top) {
      viewport().scrollTop = top;
      fireEvent.scroll(viewport());
      fireEvent(viewport(), new window.Event("scrollend"));
      assert.equal(jumpShown(), true);
    },
  };
}
const jumpShown = () =>
  screen.queryByRole("button", { name: t("task.jump_latest") }) !== null;

/** The Task's Run `id`, still going, started by `operationId` if by a message. */
function goingRun(id, operationId = null, additionalInputs = []) {
  return Object.assign(structuredClone(fixture.tasks[0].runs[0]), {
    id,
    additionalInputs,
    submission: operationId && {
      operationId,
      receivedAtUnixMs: null,
      presentationOrder: "9",
      anchorRunId: null,
      afterOutputCount: 0,
    },
  });
}
function working(task, ...runs) {
  Object.assign(task, {
    runs,
    currentRunId: runs.at(-1).id,
    currentRunPhase: "running",
    activeOperation: { kind: "run", id: runs.at(-1).id },
  });
}
/** A message waiting in the Task's queue. */
const queuedInput = (operationId, phase = "queued") => ({
  ...failedInput(operationId),
  state: "waiting",
  reason: null,
  retryAvailable: undefined,
  queue: { phase, insertBlocker: null, insertNotice: null },
});
const takenInput = (operationId) => ({
  submission: null,
  id: "1",
  afterOutputCount: 0,
  operationId,
  text: "And the tests",
  redacted: false,
  sequence: 1,
  adoptedTurn: null,
  order: null,
  state: "pending",
  transferredToRunId: null,
  continuationReason: null,
});

function typeAndSend(text, keys = {}) {
  fireEvent.change(composerInput(), { target: { value: text } });
  fireEvent.keyDown(composerInput(), { key: "Enter", ...keys });
}

// WebKit lays a size container out before nodes just inserted in it have
// boxes, which pulls the position up from the bottom; jsdom has no layout.
test("neither the conversation's scroller nor anything around it is a size container", async (ctx) => {
  await renderApp(ctx, {});
  const css = readdirSync("frontend/src", { recursive: true })
    .filter((file) => file.endsWith(".css"))
    .map((file) => readFileSync(join("frontend/src", file), "utf8"))
    .join("\n")
    .replace(/\/\*[\s\S]*?\*\//g, "");
  const declared = /(?<![\w-])container(?:-type)?\s*:/g;
  const containers = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)]
    .filter(([, , body]) => body.search(declared) >= 0)
    .map(([, selector]) => selector.trim());
  assert.ok(containers.length > 0);
  assert.equal(containers.length, css.match(declared).length);
  const found = [];
  let element = document.querySelector(".ai-conversation-viewport");
  assert.ok(element !== null);
  for (; element; element = element.parentElement)
    found.push(
      ...containers.filter((selector) => element.matches(selector)),
      ...[...element.classList].filter((name) => name.startsWith("@container")),
    );
  assert.deepEqual(found, []);
});

test("a message to an idle Task brings a scrolled-up conversation to the latest at once, and a refusal leaves it there", async (ctx) => {
  const view = layOutConversation(ctx, 2000);
  const app = await renderApp(ctx, {
    setup: (task) => (task.runs = [finishedRun()]),
  });
  view.scrollUp(300);
  typeAndSend("Check again");
  await waitFor(() => assert.equal(app.named(command.sendInput).length, 1));
  const [, { operationId }] = app.named(command.sendInput)[0];
  assert.equal(view.top(), view.latest);
  assert.equal(jumpShown(), false);
  // The message stays at the end of the conversation with its reason.
  await app.answer(command.sendInput, refused("3", operationId, "task_busy"));
  await app.viewsRead();
  assert.equal(view.top(), view.latest);
  assert.equal(screen.getAllByText("Check again").length, 1);
});

const sharedWith = (send) => ({
  state: send ? "free" : "held_idle",
  product: "metacodes",
  pid: send ? null : 4821,
  reason: null,
  sinceMs: null,
  wakeups: 0,
  previousExecution: false,
  checking: false,
  loading: false,
  loadFailed: false,
  newerFormat: false,
  root: null,
  takeover: "none",
  refusal: null,
  notice: "none",
  fromCopy: false,
  wakeupsEnded: 0,
  messageReturned: false,
  editReturned: false,
  loaded: 0,
  content: null,
  folder: null,
  controls: {
    send,
    takeOver: send ? null : true,
    rename: send,
    archive: send,
    delete: send,
    change: send,
    copy: true,
  },
});

/** What the Host writes of a Task that shares, or shared, as the App has it:
 * read by the decoder of the real connection. */
function toldByHost(name) {
  const { tasks } = JSON.parse(
    readFileSync(
      join(
        process.cwd(),
        "frontend/src/contracts/__fixtures__/shared-task.fixture",
      ),
      "utf8",
    ),
  );
  const value = productViewFixture(structuredClone(fixture));
  Object.assign(value.taskPage.task, tasks[name]);
  const { task } = decodeAppSnapshot(value).taskPage;
  return Object.fromEntries(
    Object.keys(tasks[name]).map((field) => [field, task[field]]),
  );
}

test("a Task says why its shared copy cannot be opened, what to do about it, and from then on where it is saved", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.runs = [finishedRun()]),
  });
  const banner = () =>
    [
      "shared.too_large",
      "shared.too_large_no_point",
      "shared.outgrown",
      "shared.outgrown_theirs",
      "shared.ended",
      "shared.saved_here_only",
    ].filter((id) => screen.queryByText(t(id)) !== null);
  const button = (id) => screen.queryByRole("button", { name: t(id) });
  const tell = async (name) => {
    for (const field of [
      "sharing",
      "sharingEnded",
      "sharingOutgrown",
      "savedHereOnly",
      "sharedSegments",
    ])
      delete app.task[field];
    Object.assign(app.task, toldByHost(name));
    await app.publish();
  };
  await tell("tooLargeWithoutCheckpoint");
  assert.deepEqual(banner(), ["shared.too_large_no_point"]);
  assertNotShown(button("shared.keep_unshared"), "the button");
  assert.equal(composerInput().placeholder, t("shared.placeholder.too_large"));
  await tell("tooLarge");
  assert.deepEqual(banner(), ["shared.too_large"]);
  // What the input says to look at cannot be sent away.
  assert.deepEqual(
    [...document.querySelectorAll(".shared-task-banner button")].map(
      (element) => element.textContent,
    ),
    [t("shared.keep_unshared")],
  );
  fireEvent.click(button("shared.keep_unshared"));
  await waitFor(() =>
    assert.equal(app.named(command.keepTaskUnshared).length, 1),
  );

  // It shares nothing any more, and says so for as long as it is there. One
  // that left by itself is told once more than that, and only what is known to
  // be of MetaCodes is said to be there.
  for (const [name, expected] of [
    ["savedHereOnly", ["shared.saved_here_only"]],
    ["outgrown", ["shared.outgrown"]],
    ["outgrownWithMetaCodes", ["shared.outgrown", "shared.outgrown_theirs"]],
    ["outgrownWithSomebody", ["shared.outgrown"]],
    ["sharingEnded", ["shared.ended"]],
  ]) {
    await tell(name);
    assert.deepEqual(banner(), expected, name);
  }
});

test("a message the Host refused is not sent again while another application has the conversation, and can be deleted", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (task) => (task.runs = [finishedRun()]),
  });
  typeAndSend("Check again");
  await waitFor(() => assert.equal(app.named(command.sendInput).length, 1));
  const [, { operationId }] = app.named(command.sendInput)[0];
  await app.answer(command.sendInput, refused("3", operationId, "task_busy"));
  await app.viewsRead();
  const button = (id) => screen.queryByRole("button", { name: t(id) });
  assert.equal(button("input.resend").disabled, false);

  app.task.sharing = sharedWith(false);
  await app.publish();
  assert.equal(button("input.resend").disabled, true);
  assert.equal(button("input.delete").disabled, false);
  fireEvent.click(button("input.resend"));
  assert.equal(app.named(command.sendInput).length, 1);
  assert.equal(screen.getAllByText("Check again").length, 1);

  app.task.sharing = sharedWith(true);
  await app.publish();
  assert.equal(button("input.resend").disabled, false);
  fireEvent.click(button("input.resend"));
  await waitFor(() => assert.equal(app.named(command.sendInput).length, 2));
  assert.equal(app.named(command.sendInput)[1][1].input.text, "Check again");
});

test("text selected in a reply goes along as a quote, with its card in the draft and in the message", async (ctx) => {
  // jsdom lays nothing out: a selection is drawn over the first 100 pixels.
  dom.window.Range.prototype.getClientRects = () => [
    { left: 0, top: 0, right: 100, bottom: 100 },
  ];
  ctx.after(() => delete dom.window.Range.prototype.getClientRects);
  const app = await renderApp(ctx, {
    setup: (task) => {
      const run = finishedRun();
      Object.assign(run.output, {
        response: "Use port 3000.",
        responseKind: "final",
      });
      task.runs = [run];
    },
  });
  const card = (within) =>
    [...document.querySelectorAll(`${within} .quote-card-text`)].map(
      (node) => node.textContent,
    );
  const reply = [...document.querySelectorAll("p")].find(
    (node) => node.textContent === "Use port 3000.",
  );
  const selection = document.getSelection();
  selection.setBaseAndExtent(reply.firstChild, 0, reply.firstChild, 13);
  const at = { button: 2, clientX: 10, clientY: 10 };
  fireEvent.mouseDown(reply, at);
  fireEvent.contextMenu(reply, at);
  fireEvent.click(screen.getByRole("menuitem", { name: t("quote.add") }));
  assert.deepEqual(card(".composer-quote"), ["Use port 3000"]);
  await waitFor(() =>
    assert.ok(document.activeElement === composerInput(), "no focus"),
  );
  // Quoting alone says nothing to do.
  fireEvent.keyDown(composerInput(), { key: "Enter" });
  assert.equal(app.named(command.sendInput).length, 0);
  typeAndSend("Why this one?");
  await waitFor(() => assert.equal(app.named(command.sendInput).length, 1));
  assert.deepEqual(app.named(command.sendInput)[0][1].input, {
    kind: "text",
    quotes: [{ source: "assistant", text: "Use port 3000" }],
    text: "Why this one?",
  });
  assert.deepEqual(card(".composer-quote"), []);
  assert.deepEqual(card(".message-quote"), ["Use port 3000"]);
});

test("a queued message moves nothing when it is sent, waits or starts its turn", async (ctx) => {
  const view = layOutConversation(ctx, 2000);
  const app = await renderApp(ctx, {
    setup: (task) => working(task, goingRun("7")),
  });
  view.scrollUp(300);
  typeAndSend("Afterwards");
  await waitFor(() => assert.equal(app.named(command.sendInput).length, 1));
  const [, { operationId, delivery }] = app.named(command.sendInput)[0];
  assert.equal(delivery, "next_run");
  assert.equal(view.top(), 300);
  await app.answer(command.sendInput, accepted("3", operationId));
  app.task.inputSubmissions = [queuedInput(operationId)];
  await app.publish();
  assert.equal(view.top(), 300);
  app.task.inputSubmissions = [];
  working(app.task, finishedRun({ id: "7" }), goingRun("8", operationId));
  await app.publish();
  assert.equal(view.top(), 300);
  assert.equal(jumpShown(), true);
});

/** Task 3 at work on Run 7 with two messages queued, scrolled up. */
async function queuedBehindRun(ctx, blocker = null) {
  const view = layOutConversation(ctx, 2000);
  const app = await renderApp(ctx, {
    setup: (task) => {
      working(task, goingRun("7"));
      task.inputSubmissions = ["queued-1", "queued-2"].map((id) => {
        const input = queuedInput(id);
        input.queue.insertBlocker = blocker;
        return input;
      });
    },
  });
  view.scrollUp(300);
  const buttons = () =>
    screen.getAllByRole("button", { name: t("queue.interrupt") });
  return { app, view, buttons };
}

test("Stop and send names the Run on screen, goes once, and follows its turn when that starts", async (ctx) => {
  const { app, view, buttons } = await queuedBehindRun(ctx);
  assert.equal(buttons().length, 2);
  fireEvent.click(buttons()[1]);
  fireEvent.click(buttons()[1]);
  await waitFor(() =>
    assert.equal(app.named(command.interruptWithInput).length, 1),
  );
  assert.deepEqual(app.named(command.interruptWithInput)[0][1], {
    taskId: "3",
    runId: "7",
    operationId: "queued-2",
  });
  await app.answer(command.interruptWithInput, {
    taskId: "3",
    operationId: "queued-2",
    accepted: true,
    reason: null,
  });
  // The Run is stopping: neither row can ask for that again.
  app.task.currentRunPhase = "stopping";
  app.task.runs.at(-1).phase = "stopping";
  app.task.runs.at(-1).activity = { kind: "stopping" };
  app.task.inputSubmissions = ["queued-2", "queued-1"].map((id) => {
    const input = queuedInput(id);
    input.queue.insertBlocker = "run_stopping";
    return input;
  });
  await app.publish();
  for (const button of buttons()) {
    assert.equal(button.disabled, true);
    assert.equal(button.title, t("queue.insert_blocker.run_stopping"));
  }
  assert.equal(view.top(), 300);
  app.task.inputSubmissions = [queuedInput("queued-1")];
  working(app.task, finishedRun({ id: "7" }), goingRun("8", "queued-2"));
  await app.publish();
  assert.equal(view.top(), view.latest);
  assert.equal(jumpShown(), false);
  assert.equal(app.named(command.interruptWithInput).length, 1);
});

for (const [label, sent, operation] of [
  ["queue.insert_now", command.insertInput, "input_insert"],
  ["queue.interrupt", command.interruptWithInput, "input_interrupt"],
  ["queue.edit", command.stopInput, "input_withdraw"],
  ["queue.remove", command.withdrawInput, "input_delete"],
])
  test(`a queued message's lost answer names what was asked for: ${operation}`, async (ctx) => {
    const { app } = await queuedBehindRun(ctx);
    fireEvent.click(screen.getAllByRole("button", { name: t(label) }).at(-1));
    await waitFor(() => assert.equal(app.named(sent).length, 1));
    await app.fail(sent, new Error("lost"));
    await app.viewsRead();
    assert.equal(notices(unconfirmed(operation)), 1);
  });

test("Stop and send that comes too late says so and moves nothing", async (ctx) => {
  const { app, view, buttons } = await queuedBehindRun(ctx);
  fireEvent.click(buttons()[1]);
  await waitFor(() =>
    assert.equal(app.named(command.interruptWithInput).length, 1),
  );
  await app.answer(command.interruptWithInput, {
    taskId: "3",
    operationId: "queued-2",
    accepted: false,
    reason: "run_changed",
  });
  await screen.findAllByText(t("queue.interrupt_run_changed"));
  // The message keeps its place, and starts by itself later.
  app.task.inputSubmissions = [];
  working(app.task, finishedRun({ id: "7" }), goingRun("8", "queued-2"));
  await app.publish();
  assert.equal(view.top(), 300);
  assert.equal(jumpShown(), true);
});

test("Stop and send says why the Run goes on while the last save is unconfirmed", async (ctx) => {
  const { app, buttons } = await queuedBehindRun(ctx);
  // The view is from before the Host lost track of a save.
  fireEvent.click(buttons()[1]);
  await waitFor(() =>
    assert.equal(app.named(command.interruptWithInput).length, 1),
  );
  await app.answer(
    command.interruptWithInput,
    hostFixture("refused-meanwhile").interrupt,
  );
  await screen.findAllByText(t("queue.interrupt_history_unconfirmed"));
});

test("Stop and send is offered for a message that cannot be inserted, and not for a waiting retry", async (ctx) => {
  const { app, buttons } = await queuedBehindRun(ctx, "unsupported_input");
  for (const button of buttons()) {
    assert.equal(button.disabled, false);
    assert.equal(button.title, t("queue.interrupt"));
  }
  for (const button of screen.getAllByRole("button", {
    name: t("queue.insert_now"),
  }))
    assert.equal(button.disabled, true);
  app.task.inputSubmissions = [
    { ...queuedInput("again"), input: { kind: "retry" } },
  ];
  await app.publish();
  assert.equal(
    screen.queryAllByRole("button", { name: t("queue.interrupt") }).length,
    0,
  );
});

/** The ways to add to the turn that is going; each leaves its command. */
const insertions = [
  {
    name: "Ctrl+Enter with a draft",
    inputs: [],
    insert: () => typeAndSend("And the tests", { ctrlKey: true }),
    sent: command.sendInput,
  },
  {
    name: "Insert now in the queue",
    inputs: [queuedInput("queued-1")],
    insert: () =>
      fireEvent.click(
        screen.getByRole("button", { name: t("queue.insert_now") }),
      ),
    sent: command.insertInput,
  },
];
for (const { name, inputs, insert, sent } of insertions) {
  /** Task 3 at work, its conversation scrolled up, once `insert` was sent. */
  async function inserted(ctx) {
    const view = layOutConversation(ctx, 2000);
    const app = await renderApp(ctx, {
      setup: (task) => {
        working(task, goingRun("7"));
        task.inputSubmissions = structuredClone(inputs);
      },
    });
    view.scrollUp(300);
    insert();
    await waitFor(() => assert.equal(app.named(sent).length, 1));
    const [, { operationId }] = app.named(sent)[0];
    app.task.inputSubmissions = [queuedInput(operationId, "inserting")];
    await app.publish();
    // It still waits above the Composer; the conversation shows nothing new.
    assert.equal(view.top(), 300);
    return { app, view, operationId };
  }

  test(`${name} brings the conversation to the latest once the turn takes the message`, async (ctx) => {
    const { app, view, operationId } = await inserted(ctx);
    await app.answer(sent, accepted("3", operationId));
    // Another message queued meanwhile does not take the place of this one.
    const before = app.named(command.sendInput).length;
    typeAndSend("Afterwards");
    await waitFor(() =>
      assert.equal(app.named(command.sendInput).length, before + 1),
    );
    assert.equal(view.top(), 300);
    app.task.inputSubmissions = [];
    working(app.task, goingRun("7", null, [takenInput(operationId)]));
    await app.publish();
    assert.equal(view.top(), view.latest);
    assert.equal(jumpShown(), false);
  });

  test(`${name} moves nothing when the message waits for a turn of its own after all`, async (ctx) => {
    const { app, view, operationId } = await inserted(ctx);
    app.task.inputSubmissions = [queuedInput(operationId)];
    await app.publish();
    app.task.inputSubmissions = [];
    working(app.task, finishedRun({ id: "7" }), goingRun("8", operationId));
    await app.publish();
    assert.equal(view.top(), 300);
    assert.equal(jumpShown(), true);
  });
}

for (const { name, setup, start, sent } of [
  {
    name: "Continue",
    setup: continuableTask,
    start: async () =>
      fireEvent.click(
        await screen.findByRole("button", { name: t("run.continue") }),
      ),
    sent: command.recover,
  },
  {
    name: "Retry",
    setup: (task) => {
      continuableTask(task);
      task.runs[0].recovery = { action: "retry", blocker: null };
    },
    start: async () =>
      fireEvent.click(
        await screen.findByRole("button", { name: t("run.retry") }),
      ),
    sent: command.recover,
  },
  {
    name: "Resending a message that did not run",
    setup: (task) => {
      task.runs = [finishedRun()];
      task.inputSubmissions = [failedInput()];
    },
    start: async () =>
      fireEvent.click(
        await screen.findByRole("button", { name: t("input.retry_original") }),
      ),
    sent: command.retryInput,
  },
  {
    // Its queued messages stop with the edit, which waits behind none.
    name: "Editing an earlier message",
    setup: editableTask,
    start: () => edit("Edited request"),
    sent: command.editInput,
  },
])
  test(`${name} brings the conversation to the latest once its turn starts, and moves nothing if refused`, async (ctx) => {
    const view = layOutConversation(ctx, 2000);
    const app = await renderApp(ctx, { setup });
    view.scrollUp(300);
    await start();
    await waitFor(() => assert.equal(app.named(sent).length, 1));
    const [, first] = app.named(sent)[0];
    assert.equal(view.top(), 300);
    await app.answer(sent, refused("3", first.operationId, "task_busy"));
    await app.viewsRead();
    await app.publish();
    assert.equal(view.top(), 300);
    assert.equal(jumpShown(), true);
    if (sent === command.editInput)
      fireEvent.click(screen.getByRole("button", { name: t("run.submit") }));
    else await start();
    await waitFor(() => assert.equal(app.named(sent).length, 2));
    const [, { operationId }] = app.named(sent)[1];
    await app.answer(sent, accepted("3", operationId));
    app.task.inputSubmissions = [];
    working(app.task, ...app.task.runs, goingRun("9", operationId));
    // An edit replaces turns, which starts the history over.
    if (sent === command.editInput) app.snapshot.historyEpoch = "2";
    await app.publish();
    assert.equal(view.top(), view.latest);
    assert.equal(jumpShown(), false);
  });
