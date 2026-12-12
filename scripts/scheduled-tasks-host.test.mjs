import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { initialViewScope } from "../frontend/src/contracts/contracts.ts";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The scheduled tasks page as the app mounts it (ScheduledTasks): its Host
// commands run through useHostCommand, in the generation that sent them.
// The page's own behavior is covered by scheduled-tasks.test.mjs.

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
const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { ScheduledTasks } = await vite.ssrLoadModule(
  "/src/features/scheduled-tasks/ScheduledTasks.tsx",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { NavigationProvider } = await vite.ssrLoadModule(
  "/src/stores/react/navigation.ts",
);
const { snapshotWriter } = await vite.ssrLoadModule(
  "/src/stores/snapshot-writer.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => {
  cleanup();
  snapshotWriter.clear();
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const fixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);
/** A Task the snapshot lists. */
const listedTaskId = fixture.tasks[0].id;

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

function scheduleSnapshot(change = () => undefined) {
  const state = structuredClone(fixture);
  Object.assign(state.capabilities, {
    automaticWorkspaces: true,
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
    backgroundScheduleWake: true,
  });
  state.scheduledTasks = [
    {
      id: "8",
      epoch: "1",
      title: "Review",
      titleRedacted: false,
      approvalMode: "manual",
      enabled: true,
      health: "ready",
      failureReason: null,
      admission: "runnable",
      binding: {
        status: "bound",
        modelRef: { sourceId: "metask", modelId: "old-model" },
        sourceGeneration: "1",
        protocol: "anthropic_messages",
      },
      input: { kind: "text", text: "Review every line", redacted: false },
      recurrence: {
        kind: "interval",
        startAtUnixSeconds: "1800000000",
        everySeconds: "3600",
      },
      nextRunAtUnixSeconds: "1800000000",
      occurrences: [],
    },
  ];
  change(state);
  // The snapshot the connection reads for the scheduled tasks page.
  return productStateFixture(state, {
    ...initialViewScope,
    management: "schedules",
  });
}

const commandNames = [
  "createScheduledTask",
  "updateScheduledTask",
  "setScheduledTaskEnabled",
  "runScheduledTaskNow",
  "deleteScheduledTask",
  "recoverScheduledTaskStore",
];

/**
 * ScheduledTasks under a HostProvider whose AppConnection never talks to a
 * Host: the test raises its callbacks. The session starts ready in
 * generation "1"; `refreshes` holds each wait for a committed view, which
 * the test ends; `sent` records the commands the client was given.
 */
async function renderScheduledTasks(ctx, snapshot, replies = {}) {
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
  const client = Object.fromEntries(
    commandNames.map((name) => [
      name,
      (...values) => {
        sent.push([name, ...values]);
        return replies[name]?.(...values) ?? Promise.resolve(undefined);
      },
    ]),
  );
  const opened = [];
  const navigation = {
    openTask: (taskId) => opened.push(taskId),
    openNewTaskDraft() {},
    openAppPage() {},
    openSettings() {},
  };
  snapshotWriter.accept(snapshot);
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
      createElement(
        HostProvider,
        { client },
        createElement(
          NavigationProvider,
          { value: navigation },
          createElement(ScheduledTasks),
        ),
      ),
    ),
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return { raise, refreshes, sent, opened };
}

const runNow = () => screen.getByRole("button", { name: "Run now" });

/**
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, the whole document and React's fibers
 * included, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

test("a command waits for the committed view in its generation, then the page goes on", async (ctx) => {
  const { refreshes, sent, opened } = await renderScheduledTasks(
    ctx,
    scheduleSnapshot(),
    {
      runScheduledTaskNow: async (id) => ({
        scheduledTaskId: id,
        taskId: listedTaskId,
        accepted: true,
      }),
    },
  );
  fireEvent.click(runNow());
  assert.deepEqual(sent, [["runScheduledTaskNow", "8", "1"]]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(runNow().disabled, true);
  assert.deepEqual(opened, []);
  await act(async () => refreshes[0].resolve());
  // The listed Task opens through the app's navigation.
  assert.deepEqual(opened, [listedTaskId]);
  assert.equal(runNow().disabled, false);
});

test("a failure waits for the committed view too, then shows on the page", async (ctx) => {
  const { refreshes } = await renderScheduledTasks(ctx, scheduleSnapshot(), {
    runScheduledTaskNow: async () => {
      throw new Error("rejected");
    },
  });
  fireEvent.click(runNow());
  await waitFor(() => assert.equal(refreshes.length, 1));
  assertNotShown(document.querySelector(".scheduled-error"), "an error");
  await act(async () => refreshes[0].resolve());
  assert.equal(
    document.querySelector(".scheduled-error")?.textContent,
    "MetaWork could not complete this schedule change.",
  );
});

// Plan §5.2, D9: these results reached the page before the migration.

test("a result that arrives in a newer generation is dropped: no refresh, no Task opened", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes, opened } = await renderScheduledTasks(
    ctx,
    scheduleSnapshot(),
    { runScheduledTaskNow: () => reply.promise },
  );
  fireEvent.click(runNow());
  assert.equal(runNow().disabled, true);
  await raise("onGeneration", "2");
  // The new generation's page has nothing in flight.
  assert.equal(runNow().disabled, false);
  await act(async () =>
    reply.resolve({
      scheduledTaskId: "8",
      taskId: listedTaskId,
      accepted: true,
    }),
  );
  assert.equal(refreshes.length, 0);
  assert.deepEqual(opened, []);
});

test("a failure that arrives in a newer generation shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderScheduledTasks(
    ctx,
    scheduleSnapshot(),
    { runScheduledTaskNow: () => reply.promise },
  );
  fireEvent.click(runNow());
  await raise("onGeneration", "2");
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(refreshes.length, 0);
  assertNotShown(document.querySelector(".scheduled-error"), "an error");
});

test("a new generation shows a page of its own: an open editor and its draft close", async (ctx) => {
  const { raise } = await renderScheduledTasks(ctx, scheduleSnapshot());
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Work summary" },
  });
  assert.ok(screen.getByRole("dialog", { name: "New schedule" }));
  await raise("onGeneration", "2");
  await waitFor(() =>
    assertNotShown(
      screen.queryByRole("dialog", { name: "New schedule" }),
      "the editor",
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "New" }));
  assert.equal(screen.getByLabelText("Name").value, "");
});

test("store recovery confirmed after the session became unavailable is not sent", async (ctx) => {
  const snapshot = scheduleSnapshot((state) => {
    state.capabilities.scheduledTaskPersistenceHealth = "write_failed";
    state.capabilities.scheduledTaskRecoveryAvailable = true;
  });
  const { raise, sent } = await renderScheduledTasks(ctx, snapshot, {
    recoverScheduledTaskStore: async () => ({ outcome: "recovered" }),
  });
  fireEvent.click(
    screen.getByRole("button", { name: "Start with a clean store" }),
  );
  const dialog = await screen.findByRole("alertdialog");
  await raise("onReady", false);
  fireEvent.click(
    within(dialog).getByRole("button", { name: "Retain file and reset" }),
  );
  await waitFor(() =>
    assert.match(
      document.body.textContent,
      /The store could not be replaced\./,
    ),
  );
  assert.deepEqual(sent, []);
});
