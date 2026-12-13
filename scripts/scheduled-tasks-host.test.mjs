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
const { ScheduledTasksPage } = await vite.ssrLoadModule(
  "/src/features/scheduled-tasks/ScheduledTasksPage.tsx",
);
const { useScheduledTaskCommands } = await vite.ssrLoadModule(
  "/src/features/scheduled-tasks/hooks.ts",
);
const { useNavigationActions } = await vite.ssrLoadModule(
  "/src/stores/react/navigation.ts",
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

const requestNames = [
  "create",
  "update",
  "setEnabled",
  "runNow",
  "delete",
  "recoverStore",
];

/**
 * ScheduledTasks under a HostProvider whose AppConnection never talks to a
 * Host: the test raises its callbacks. The session starts ready in
 * generation "1"; `refreshes` holds each wait for a committed view, which
 * the test ends; `sent` records the commands the client was given.
 * Navigation records the Tasks it opens; `move(place)` puts the person
 * somewhere else, as the app layer would on a change of page, Settings or
 * search. `view` replaces ScheduledTasks.
 */
async function renderScheduledTasks(
  ctx,
  snapshot,
  replies = {},
  view = createElement(ScheduledTasks),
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
    scheduledTasks: Object.fromEntries(
      requestNames.map((name) => [
        name,
        (...values) => {
          sent.push([name, ...values]);
          return replies[name]?.(...values) ?? Promise.resolve(undefined);
        },
      ]),
    ),
  };
  const opened = [];
  let place = {
    route: "scheduled-tasks",
    settingsOpen: false,
    searchOpen: false,
  };
  const navigation = {
    openTask: (taskId) => opened.push(taskId),
    openNewTaskDraft() {},
    openAppPage() {},
    openSettings() {},
    currentPlace: () => place,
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
        createElement(NavigationProvider, { value: navigation }, view),
      ),
    ),
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  const move = (next) => {
    place = next;
  };
  return { raise, refreshes, sent, opened, move };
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
      runNow: async (id) => ({
        scheduledTaskId: id,
        taskId: listedTaskId,
        accepted: true,
      }),
    },
  );
  fireEvent.click(runNow());
  assert.deepEqual(sent, [["runNow", "8", "1"]]);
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
    runNow: async () => {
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
    { runNow: () => reply.promise },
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
    { runNow: () => reply.promise },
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
    recoverStore: async () => ({ outcome: "recovered" }),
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

// Run now opens the Task it started (plan §10.8, after migration 1).

/** The snapshot after the Host started Task 9 for the schedule. */
function startedSnapshot(change = () => undefined) {
  return scheduleSnapshot((state) => {
    state.tasks.push({
      ...structuredClone(fixture.tasks[0]),
      id: "9",
      title: "Scheduled run",
    });
    change(state);
  });
}
const started = async (id) => ({
  scheduledTaskId: id,
  taskId: "9",
  accepted: true,
});

/** The Host's reply, then the view committed after it, which lists Task 9. */
async function confirm(refreshes) {
  await waitFor(() => assert.equal(refreshes.length, 1));
  snapshotWriter.accept(startedSnapshot());
  await act(async () => refreshes[0].resolve());
}

test("Run now opens the Task it started once the Host has confirmed it", async (ctx) => {
  const { refreshes, opened } = await renderScheduledTasks(
    ctx,
    scheduleSnapshot(),
    { runNow: started },
  );
  fireEvent.click(runNow());
  // Not on the click, and not on the reply alone: the committed view first.
  assert.deepEqual(opened, []);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.deepEqual(opened, []);
  await confirm(refreshes);
  assert.deepEqual(opened, ["9"]);
});

test("Run now confirmed after the person moved opens nothing", async (ctx) => {
  for (const elsewhere of [
    { route: "skills", settingsOpen: false, searchOpen: false },
    { route: "scheduled-tasks", settingsOpen: true, searchOpen: false },
    { route: "scheduled-tasks", settingsOpen: false, searchOpen: true },
    // Left and came back: a place of its own, though equal.
    { route: "scheduled-tasks", settingsOpen: false, searchOpen: false },
  ]) {
    const { refreshes, opened, move } = await renderScheduledTasks(
      ctx,
      scheduleSnapshot(),
      { runNow: started },
    );
    fireEvent.click(runNow());
    move(elsewhere);
    await confirm(refreshes);
    assert.deepEqual(opened, [], JSON.stringify(elsewhere));
    cleanup();
    snapshotWriter.clear();
  }
});

test("Run now confirmed while a schedule is open in the editor leaves it open", async (ctx) => {
  const { refreshes, opened } = await renderScheduledTasks(
    ctx,
    scheduleSnapshot(),
    { runNow: started },
  );
  fireEvent.click(runNow());
  fireEvent.click(screen.getByRole("button", { name: "Edit" }));
  await confirm(refreshes);
  assert.deepEqual(opened, []);
  assert.ok(screen.getByRole("dialog"));
});

test("a run the schedule starts on its own opens nothing", async (ctx) => {
  const { sent, opened } = await renderScheduledTasks(ctx, scheduleSnapshot());
  await act(async () =>
    snapshotWriter.accept(
      startedSnapshot((state) => {
        state.scheduledTasks[0].occurrences = [
          // Started by its timer, not by the person.
          {
            plannedAtUnixSeconds: "1799996400",
            triggeredAtUnixSeconds: "1799996400",
            source: "timer",
            result: "submitted",
            taskId: "9",
            reason: null,
            taskOutcome: null,
            taskCause: null,
            unapprovedSteps: false,
            awaitingApproval: false,
          },
        ];
      }),
    ),
  );
  assert.deepEqual(sent, []);
  assert.deepEqual(opened, []);
});

test("a Run now the Host refuses opens nothing and says why", async (ctx) => {
  const { refreshes, opened } = await renderScheduledTasks(
    ctx,
    scheduleSnapshot(),
    {
      runNow: async () => {
        throw new Error("rejected");
      },
    },
  );
  fireEvent.click(runNow());
  await waitFor(() => assert.equal(refreshes.length, 1));
  await act(async () => refreshes[0].resolve());
  assert.deepEqual(opened, []);
  assert.equal(
    document.querySelector(".scheduled-error")?.textContent,
    "MetaWork could not complete this schedule change.",
  );
});

// Without the generation key: the page that sent a command stays mounted
// in the new generation, and its own cleanup must end what it holds in
// flight once the old result arrives (plan §10.10, the stale rejection).

/** The page with the feature's commands, as one generation's page. */
function UnkeyedScheduledTasksPage({ snapshot }) {
  const commands = useScheduledTaskCommands();
  const navigation = useNavigationActions();
  return createElement(ScheduledTasksPage, {
    snapshot,
    disabled: false,
    bridgeUnavailable: false,
    onCreate: commands.create,
    onUpdate: commands.update,
    onSetEnabled: commands.setEnabled,
    onRunNow: commands.runNow,
    onDelete: commands.remove,
    onRecover: () => commands.recover(snapshot.revision),
    onOpenTask: navigation.openTask,
  });
}

function renderUnkeyed(ctx, snapshot, replies) {
  return renderScheduledTasks(
    ctx,
    snapshot,
    replies,
    createElement(UnkeyedScheduledTasksPage, { snapshot }),
  );
}

test("without the generation key, an older generation's result ends busy, shows nothing and opens no Task", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes, opened } = await renderUnkeyed(
    ctx,
    scheduleSnapshot(),
    { runNow: () => reply.promise },
  );
  fireEvent.click(runNow());
  await raise("onGeneration", "2");
  // The same page: its command is still in flight.
  assert.equal(runNow().disabled, true);
  await act(async () =>
    reply.resolve({
      scheduledTaskId: "8",
      taskId: listedTaskId,
      accepted: true,
    }),
  );
  assert.equal(runNow().disabled, false);
  assert.equal(refreshes.length, 0);
  assert.deepEqual(opened, []);
  assertNotShown(document.querySelector(".scheduled-error"), "an error");
});

test("without the generation key, an older generation's failure ends busy and shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise } = await renderUnkeyed(ctx, scheduleSnapshot(), {
    runNow: () => reply.promise,
  });
  fireEvent.click(runNow());
  await raise("onGeneration", "2");
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(runNow().disabled, false);
  assertNotShown(document.querySelector(".scheduled-error"), "an error");
});

test("without the generation key, an older generation's store recovery ends its confirmation's busy and shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise } = await renderUnkeyed(
    ctx,
    scheduleSnapshot((state) => {
      state.capabilities.scheduledTaskPersistenceHealth = "write_failed";
      state.capabilities.scheduledTaskRecoveryAvailable = true;
    }),
    { recoverStore: () => reply.promise },
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Start with a clean store" }),
  );
  const dialog = await screen.findByRole("alertdialog");
  fireEvent.click(
    within(dialog).getByRole("button", { name: "Retain file and reset" }),
  );
  assert.ok(within(dialog).getByRole("button", { name: "Recovering…" }));
  await raise("onGeneration", "2");
  await act(async () => reply.resolve({ outcome: "recovered" }));
  const confirm = within(dialog).getByRole("button", {
    name: "Retain file and reset",
  });
  assert.equal(confirm.disabled, false);
  assert.equal(
    document.body.textContent.includes("The store could not be replaced."),
    false,
  );
});
