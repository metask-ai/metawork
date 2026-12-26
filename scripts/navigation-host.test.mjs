import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { Profiler, createElement } from "react";
import { createServer } from "vite";

import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// Navigation as the whole App runs it: Settings and search over the page and
// where focus goes when they close, the keyboard shortcuts, a notification
// that opens a Task, the Task that opens once a committed view lists it, and
// the completion a Task shown in the foreground acknowledges. The
// AppConnection never talks to a Host: the test raises its callbacks, so a
// snapshot, a new generation and each wait for a committed view happen where
// the test says. The one Host command, marking a completion seen, is
// answered at the client's transport, by command name.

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
      "KeyboardEvent",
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
// The window has the person's attention, wide enough for the Task stage to
// show beside the Task list: the completion of a Task in view is seen.
document.hasFocus = () => true;
window.innerWidth = 1600;

const { act, cleanup, fireEvent, render, screen, waitFor, within } =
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
const { snapshotStore } = await vite.ssrLoadModule("/src/stores/snapshot.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const { ScheduledTaskRequests } = await vite.ssrLoadModule(
  "/src/services/requests/scheduled-tasks.ts",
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
const markSeenCommand = "metawork.tasks.markCompletionSeen";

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
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, the whole document and React's fibers
 * included, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

/** Waits until `element` has focus, comparing identity, never the element. */
function waitForFocus(element, what) {
  return waitFor(() =>
    assert.ok(document.activeElement === element, `${what} has no focus`),
  );
}

/** An idle Task of the fixture's project, with no Run going. */
function idleTask(id, title, extra = {}) {
  return {
    ...structuredClone(fixture.tasks[0]),
    id,
    title,
    recentOrder: id,
    currentRunPhase: null,
    activeOperation: null,
    pendingUi: null,
    unreadCompletionRunId: null,
    currentRunId: "0",
    ...extra,
  };
}

/**
 * The whole App over an AppConnection the test drives. The session connects
 * in generation "1" with two Tasks listed, "First task" (3) and "Second
 * task" (5), and the new task's draft shown. `refreshes` holds each wait for
 * a committed view, which the test ends; `sent` records the completions the
 * transport was asked to mark seen, answered by `markSeen`. `shortcut` and
 * `notify` raise the client's native shortcut and notification events.
 */
async function renderApp(ctx, { tasks, markSeen, onCommit } = {}) {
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
  let shortcut = () => {};
  let notification = () => {};
  let notificationUnavailable = () => {};
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: (consume) => {
      shortcut = consume;
      nativeShortcut = consume;
      return () => {};
    },
    onHostSignal: () => () => {},
    onTaskOpen: (consume, unavailable) => {
      notification = consume;
      notificationUnavailable = unavailable;
      return () => {};
    },
    onFileDrop: () => () => {},
  }))
    ctx.mock.method(BridgeClient.prototype, name, fn);
  const sent = [];
  const invoke = BridgeClient.prototype.invoke;
  ctx.mock.method(
    BridgeClient.prototype,
    "invoke",
    function (command, payload, ...rest) {
      if (command === markSeenCommand) {
        sent.push(payload);
        return markSeen
          ? markSeen(payload)
          : Promise.resolve({ ...payload, marked: true });
      }
      return invoke.call(this, command, payload, ...rest);
    },
  );

  const snapshot = structuredClone(fixture);
  snapshot.tasks = tasks ?? [
    idleTask("3", "First task"),
    idleTask("5", "Second task"),
  ];
  const app = createElement(
    I18nContext.Provider,
    { value: { locale: "en-US", setLocale() {}, t } },
    createElement(App),
  );
  render(
    onCommit
      ? createElement(Profiler, { id: "app", onRender: onCommit }, app)
      : app,
  );
  await waitFor(() => assert.equal(connections.length, 1));
  const connection = () => connections.at(-1);
  const raise = (name, ...values) =>
    act(() => connection().callbacks[name](...values));
  const view = () => productStateFixture(snapshot, connection().scope);
  let generation = "1";
  /** The Host's snapshot, as the connection delivers its next revision. */
  const publish = () => {
    snapshot.revision = String(BigInt(snapshot.revision) + 1n);
    return raise("onSnapshot", view(), generation);
  };
  /** A new connection generation, connected as AppConnection does it. */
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
    assert.ok(taskRow(snapshot.tasks[0].id), "the Tasks are listed"),
  );
  return {
    snapshot,
    sent,
    refreshes,
    raise,
    publish,
    connect,
    scope: () => connection().scope,
    /**
     * The Host's next revision delivered inside the caller's act scope: it is
     * accepted at once and rendered only when that scope ends.
     */
    accept: () => {
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      connection().callbacks.onSnapshot(view(), generation);
    },
    /** `view` delivered as is, inside the caller's act scope. */
    deliver: (view) => connection().callbacks.onSnapshot(view, generation),
    shortcut: (detail) => act(async () => shortcut(detail)),
    notify: (target) => act(async () => notification(target)),
    notifyUnavailable: (error) =>
      act(async () => notificationUnavailable(error)),
    /** Ends the latest wait for a committed view. */
    refreshed: async () => {
      await waitFor(() => assert.ok(refreshes.length > 0, "a view is awaited"));
      await act(async () => refreshes.at(-1).resolve());
    },
  };
}

const taskRow = (id) => document.querySelector(`[data-task-id="${id}"]`);
const taskButton = (id) => {
  const row = taskRow(id);
  assert.ok(row, `Task ${id} is listed`);
  return row.querySelector("button") ?? row;
};
const openedTask = (id) =>
  document.querySelector(
    `.task-list [data-task-id="${id}"][aria-current="page"]`,
  ) !== null;
const settingsDialog = () =>
  screen.queryByRole("dialog", { name: t("settings.title") });
const searchDialog = () =>
  screen.queryByRole("dialog", { name: t("search.title") });
const searchButton = () =>
  screen.getByRole("button", { name: t("search.open") });
/** What the Host sends for each native shortcut (`app.zon`). */
let nativeShortcut = () => {};
const keyboard = (key) =>
  act(async () =>
    nativeShortcut({ id: { k: "search.open", n: "task.new" }[key] }),
  );

/** Opens a Task from the list, and the Host shows it. */
async function openTask(app, id) {
  await act(async () => fireEvent.click(taskButton(id)));
  await app.publish();
  await waitFor(() => assert.ok(openedTask(id), `Task ${id} is open`));
}

test("a press the interface itself sees opens nothing: each shortcut arrives once, from the Host", async (ctx) => {
  const app = await renderApp(ctx);
  await openTask(app, "3");
  for (const key of ["k", "n", ","])
    for (const modifier of ["ctrlKey", "metaKey"])
      await act(async () =>
        fireEvent.keyDown(window, { key, [modifier]: true }),
      );
  assert.ok(searchDialog() === null);
  assert.ok(settingsDialog() === null);
  assert.ok(openedTask("3"));
  await keyboard("k");
  assert.ok(searchDialog() !== null);
});

test("Settings opens over the page and keeps it mounted; closing returns focus where it was", async (ctx) => {
  const app = await renderApp(ctx);
  await openTask(app, "3");
  const opener = taskButton("5");
  opener.focus();
  await app.shortcut({ id: "settings.open" });
  const settings = await waitFor(() => {
    const dialog = settingsDialog();
    assert.ok(dialog, "Settings is shown");
    return dialog;
  });
  // Over the page, not instead of it: the page under it stays, inert.
  assert.ok(
    document.querySelector(".app-overlay-layer")?.contains(settings) === true,
    "Settings is in the overlay layer",
  );
  assert.equal(
    document.querySelector(".app-columns")?.hasAttribute("inert"),
    true,
    "the page under Settings is inert",
  );
  assert.ok(taskRow("3"), "the Task list stays mounted");
  assert.ok(openedTask("3"), "the open Task stays open under Settings");
  assert.equal(app.scope().taskId, "3", "the Task's view stays in scope");
  fireEvent.keyDown(settings, { key: "Escape" });
  await waitFor(() => assertNotShown(settingsDialog(), "Settings"));
  await waitForFocus(opener, "the element Settings was opened from");
  assert.ok(openedTask("3"), "the Task is still open");
});

test("Back closes Settings and returns focus; the settings shortcut waits for the session and the rename", async (ctx) => {
  const app = await renderApp(ctx);
  const opener = searchButton();
  opener.focus();
  await app.shortcut({ id: "settings.open" });
  await waitFor(() => assert.ok(settingsDialog(), "Settings is shown"));
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: t("settings.back") })),
  );
  await waitFor(() => assertNotShown(settingsDialog(), "Settings"));
  await waitForFocus(opener, "the search button");
  // Another shortcut does nothing here.
  await app.shortcut({ id: "app.other" });
  assertNotShown(settingsDialog(), "Settings");
  // Unavailable while the session is.
  await app.raise("onReady", false);
  await app.shortcut({ id: "settings.open" });
  assertNotShown(settingsDialog(), "Settings");
  await app.raise("onReady", true);
  // And while a Task is being renamed.
  await act(async () =>
    fireEvent.click(
      taskRow("3")
        .closest(".task-list-entry")
        .querySelector(".task-list-menu-trigger"),
    ),
  );
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("menuitem", { name: t("task.rename") }),
    ),
  );
  await waitFor(() =>
    assert.ok(screen.getByRole("dialog", { name: t("task.rename_title") })),
  );
  await app.shortcut({ id: "settings.open" });
  assertNotShown(settingsDialog(), "Settings");
});

test("Cmd+K opens search and Escape returns focus to what had it; it waits for the session", async (ctx) => {
  const app = await renderApp(ctx);
  await app.raise("onReady", false);
  await keyboard("k");
  assertNotShown(searchDialog(), "Search");
  await app.raise("onReady", true);
  const opener = taskButton("5");
  opener.focus();
  await keyboard("k");
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  assert.equal(app.scope().search, true, "the Host's search is in scope");
  const input = screen.getByRole("combobox", { name: t("search.title") });
  await waitForFocus(input, "the search field");
  fireEvent.keyDown(input, { key: "Escape" });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  await waitForFocus(opener, "the element search was opened from");
  assert.equal(app.scope().search, false, "search left the scope");
});

test("the search button opens search, and closing it returns focus to the button", async (ctx) => {
  await renderApp(ctx);
  searchButton().focus();
  await act(async () => fireEvent.click(searchButton()));
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: t("common.close") })),
  );
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  await waitForFocus(searchButton(), "the search button");
});

test("Escape closes search over Settings first, then Settings, each returning focus", async (ctx) => {
  const app = await renderApp(ctx);
  const opener = searchButton();
  opener.focus();
  await app.shortcut({ id: "settings.open" });
  const settings = await waitFor(() => {
    const dialog = settingsDialog();
    assert.ok(dialog, "Settings is shown");
    return dialog;
  });
  const inSettings = settings.querySelector("button");
  inSettings.focus();
  await keyboard("k");
  const input = await screen.findByRole("combobox", {
    name: t("search.title"),
  });
  fireEvent.keyDown(input, { key: "Escape" });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  assert.ok(settingsDialog(), "Settings is still shown");
  await waitForFocus(inSettings, "the Settings control search opened from");
  fireEvent.keyDown(settingsDialog(), { key: "Escape" });
  await waitFor(() => assertNotShown(settingsDialog(), "Settings"));
  await waitForFocus(opener, "the element Settings was opened from");
});

test("a query reaches the Host after a pause, and its page shows; a result opens its Task over Settings and focuses it", async (ctx) => {
  const app = await renderApp(ctx);
  app.snapshot.searchIndex = {
    stale: false,
    results: [
      {
        taskId: "5",
        runId: null,
        part: "title",
        kind: "task",
        detail: "Second task",
      },
    ],
    nextCursor: null,
  };
  await app.shortcut({ id: "settings.open" });
  await waitFor(() => assert.ok(settingsDialog(), "Settings is shown"));
  await keyboard("k");
  const input = await screen.findByRole("combobox", {
    name: t("search.title"),
  });
  fireEvent.change(input, { target: { value: "second" } });
  // Not at once: after the pause, and from the start of the results.
  assert.equal(app.scope().searchQuery, "");
  await waitFor(() => assert.equal(app.scope().searchQuery, "second"));
  assert.equal(app.scope().searchCursor, null);
  await app.publish();
  const result = await screen.findByRole("option", { name: /Second task/ });
  await act(async () => fireEvent.click(result));
  // The Task opens with the Host's next view, and then search and Settings
  // both close and the Task's stage has focus.
  await app.publish();
  await waitFor(() => assert.ok(openedTask("5"), "Task 5 is open"));
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  assertNotShown(settingsDialog(), "Settings");
  await waitForFocus(
    document.querySelector(".task-stage"),
    "the stage of the Task the result opened",
  );
  assert.equal(app.scope().search, false);
});

test("a result the latest view no longer lists says so and opens nothing", async (ctx) => {
  const app = await renderApp(ctx);
  app.snapshot.searchIndex = {
    stale: false,
    results: [
      {
        taskId: "5",
        runId: null,
        part: "title",
        kind: "task",
        detail: "Second task",
      },
    ],
    nextCursor: null,
  };
  await keyboard("k");
  const input = await screen.findByRole("combobox", {
    name: t("search.title"),
  });
  fireEvent.change(input, { target: { value: "second" } });
  await waitFor(() => assert.equal(app.scope().searchQuery, "second"));
  await app.publish();
  const result = await screen.findByRole("option", { name: /Second task/ });
  // The Host drops the Task, and the view that says so is accepted before
  // the result shown from the earlier one is clicked.
  await act(async () => {
    app.snapshot.tasks = app.snapshot.tasks.filter((task) => task.id !== "5");
    app.snapshot.searchIndex = { stale: false, results: [], nextCursor: null };
    app.accept();
    fireEvent.click(result);
  });
  await waitFor(() =>
    assert.ok(screen.getByText(t("search.result_unavailable"))),
  );
  assert.ok(searchDialog(), "search stays open");
  assert.equal(openedTask("5"), false);
  // A new query is no longer about that result.
  fireEvent.change(input, { target: { value: "second task" } });
  assertNotShown(
    screen.queryByText(t("search.result_unavailable")),
    "the earlier result's failure",
  );
});

test("Cmd+N opens the new task's draft and focuses the composer", async (ctx) => {
  const app = await renderApp(ctx);
  await openTask(app, "3");
  await keyboard("n");
  await waitFor(() =>
    assert.ok(document.querySelector('.workbench-view[data-view="new-task"]')),
  );
  assert.equal(openedTask("3"), false);
  await waitForFocus(
    document.querySelector(".composer textarea, textarea"),
    "the composer",
  );
  // Ignored while the session is unavailable.
  await openTask(app, "3");
  await app.raise("onReady", false);
  await keyboard("n");
  assert.ok(openedTask("3"), "the Task stays open");
});

test("a notification opens its Task once the committed view lists it, over Settings and search, without moving focus back", async (ctx) => {
  const app = await renderApp(ctx);
  await openTask(app, "3");
  const opener = searchButton();
  opener.focus();
  await app.shortcut({ id: "settings.open" });
  await waitFor(() => assert.ok(settingsDialog(), "Settings is shown"));
  await keyboard("k");
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  const before = app.refreshes.length;
  await app.notify({ generation: "1", taskId: "5" });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  assertNotShown(settingsDialog(), "Settings");
  // It waits for the Host's view: not open before it.
  assert.equal(app.refreshes.length, before + 1);
  assert.equal(openedTask("5"), false);
  await app.publish();
  await waitFor(() => assert.ok(openedTask("5"), "Task 5 is open"));
  await act(async () => app.refreshes.at(-1).resolve());
  assert.ok(taskListNotice() === null);
  // Focus went with the notification, not back to the search button.
  await act(() => new Promise((resolve) => setTimeout(resolve, 50)));
  assert.ok(document.activeElement !== opener, "focus returned to the opener");
});

const taskListNotice = () =>
  document.querySelector(".task-list > .task-list-notice");
const shellLeftOpen = () =>
  document.querySelector(".app-window").dataset.leftOpen === "true";
const liveRegion = () => document.querySelector(".app-window > [role=status]");

test("a notification for a Task the committed view does not list opens the Task list, which says so", async (ctx) => {
  const app = await renderApp(ctx);
  // The person had put the Task list away.
  fireEvent.click(
    screen.getByRole("button", { name: t("app.toggle_sidebar") }),
  );
  await waitFor(() => assert.equal(shellLeftOpen(), false));
  await app.notify({ generation: "1", taskId: "99" });
  await app.publish();
  await app.refreshed();
  const text = t("tasks.notification_task_missing");
  await waitFor(() => assert.equal(taskListNotice()?.textContent, text));
  assert.equal(shellLeftOpen(), true);
  assert.equal(liveRegion().textContent, text);
  assert.equal(
    document.querySelector('.task-list [aria-current="page"]') === null,
    true,
  );
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  // A later view that lists it opens nothing: the wait has ended.
  app.snapshot.tasks.push(idleTask("99", "Late task"));
  await app.publish();
  await waitFor(() => assert.ok(taskRow("99"), "Task 99 is listed"));
  assert.equal(openedTask("99"), false);
  // The person dismisses it.
  fireEvent.click(
    within(taskListNotice()).getByRole("button", {
      name: t("feedback.dismiss"),
    }),
  );
  assert.ok(taskListNotice() === null);
});

test("the Task list stops saying a notification's Task was missing once a Task opens, a new one begins, or a notification finds its Task", async (ctx) => {
  const app = await renderApp(ctx);
  const missing = async () => {
    await app.notify({ generation: "1", taskId: "99" });
    await app.publish();
    await app.refreshed();
    await waitFor(() => assert.ok(taskListNotice()));
  };
  await missing();
  fireEvent.click(taskButton("5"));
  await waitFor(() => assert.ok(openedTask("5"), "Task 5 is open"));
  assert.ok(taskListNotice() === null);
  await missing();
  await act(async () =>
    fireEvent.click(screen.getAllByRole("button", { name: "New task" })[0]),
  );
  await waitFor(() => assert.ok(taskListNotice() === null));
  await missing();
  await app.notify({ generation: "1", taskId: "5" });
  await app.publish();
  await app.refreshed();
  await waitFor(() => assert.ok(taskListNotice() === null));
});

test("a notification the client cannot read opens the Task list and says so", async (ctx) => {
  const app = await renderApp(ctx);
  await app.notifyUnavailable(new Error("unreadable event"));
  assert.equal(
    taskListNotice()?.textContent,
    t("tasks.notification_task_missing"),
  );
  assert.equal(liveRegion().textContent, t("tasks.notification_task_missing"));
});

test("on a narrow window the Task list opens as the drawer", async (ctx) => {
  const width = window.innerWidth;
  window.innerWidth = 600;
  try {
    const app = await renderApp(ctx);
    assert.equal(shellLeftOpen(), false);
    await app.notifyUnavailable(new Error("unreadable event"));
    await waitFor(() => assert.equal(shellLeftOpen(), true));
    assert.ok(document.querySelector(".panel-scrim"));
    assert.ok(taskListNotice());
  } finally {
    window.innerWidth = width;
  }
});

test("a notification waits for the session, follows a newer generation, and drops an older one", async (ctx) => {
  const app = await renderApp(ctx);
  // Waits while the session is unavailable.
  await app.raise("onReady", false);
  const before = app.refreshes.length;
  await app.notify({ generation: "1", taskId: "5" });
  assert.equal(app.refreshes.length, before);
  await app.raise("onReady", true);
  await waitFor(() => assert.equal(app.refreshes.length, before + 1));
  await app.publish();
  await waitFor(() => assert.ok(openedTask("5"), "Task 5 is open"));
  await act(async () => app.refreshes.at(-1).resolve());
  // One of a generation the session has not reached waits for it.
  await openTask(app, "3");
  const waiting = app.refreshes.length;
  await app.notify({ generation: "2", taskId: "5" });
  assert.equal(app.refreshes.length, waiting);
  await app.connect("2");
  await waitFor(() => assert.equal(app.refreshes.length, waiting + 1));
  await app.publish();
  await waitFor(() => assert.ok(openedTask("5"), "Task 5 is open"));
  await act(async () => app.refreshes.at(-1).resolve());
  // One of an older generation is dropped.
  await openTask(app, "3");
  const dropped = app.refreshes.length;
  await app.notify({ generation: "1", taskId: "5" });
  await act(() => new Promise((resolve) => setTimeout(resolve, 50)));
  assert.equal(app.refreshes.length, dropped);
  assert.ok(openedTask("3"), "Task 3 stays open");
});

test("a waiting Task opens in the very commit that first lists it", async (ctx) => {
  const commits = [];
  const app = await renderApp(ctx, {
    onCommit: () =>
      commits.push({ listed: taskRow("9") !== null, open: openedTask("9") }),
  });
  await app.notify({ generation: "1", taskId: "9" });
  app.snapshot.tasks.push(idleTask("9", "Waited task"));
  await app.publish();
  await waitFor(() => assert.ok(openedTask("9"), "Task 9 is open"));
  const listed = commits.filter((commit) => commit.listed);
  assert.ok(listed.length > 0);
  assert.deepEqual(
    listed.filter((commit) => !commit.open),
    [],
    "a commit listed Task 9 without opening it",
  );
});

test("the inbox page leaves in the very commit whose snapshot ends the inbox", async (ctx) => {
  const commits = [];
  const app = await renderApp(ctx, {
    onCommit: () =>
      commits.push({
        inboxPage: document.querySelector(".sidebar-inbox-navigation") !== null,
        inboxListed:
          screen.queryByRole("button", { name: t("inbox.title") }) !== null,
      }),
  });
  app.snapshot.inbox = { ...app.snapshot.inbox, state: "checking" };
  await app.publish();
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("button", { name: t("inbox.title") }),
    ),
  );
  await waitFor(() =>
    assert.ok(document.querySelector(".sidebar-inbox-navigation")),
  );
  commits.length = 0;
  app.snapshot.inbox = { ...app.snapshot.inbox, state: "unavailable" };
  await app.publish();
  await waitFor(() =>
    assertNotShown(
      document.querySelector(".sidebar-inbox-navigation"),
      "the inbox page",
    ),
  );
  assert.ok(document.querySelector(".task-list"), "the Task list is back");
  assert.ok(commits.length > 0);
  assert.deepEqual(
    commits.filter((commit) => commit.inboxPage && !commit.inboxListed),
    [],
    "a commit showed the inbox page without an inbox",
  );
  // A new generation ends it too.
  app.snapshot.inbox = { ...app.snapshot.inbox, state: "checking" };
  await app.publish();
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("button", { name: t("inbox.title") }),
    ),
  );
  await waitFor(() =>
    assert.ok(document.querySelector(".sidebar-inbox-navigation")),
  );
  commits.length = 0;
  await app.raise("onGeneration", "2");
  assertNotShown(
    document.querySelector(".sidebar-inbox-navigation"),
    "the inbox page",
  );
  assert.deepEqual(
    commits.filter((commit) => commit.inboxPage && !commit.inboxListed),
    [],
    "a commit showed the inbox page without an inbox",
  );
});

test("a request that needs the person is shown where it waits, with nothing else pointing at it", async (ctx) => {
  const request = {
    requestId: "11",
    runId: "7",
    order: "90",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    args: "npm test",
    presentation: null,
    availableChoices: ["deny_once", "allow_once"],
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest",
    candidate: null,
    remember: null,
    onceOnly: null,
    reason: null,
    unattendedDeadlineUnixMs: null,
  };
  const app = await renderApp(ctx, {
    tasks: [
      {
        ...idleTask("3", "First task"),
        currentRunPhase: "waiting_ui",
        pendingUi: request,
      },
    ],
  });
  await openTask(app, "3");
  // The list row says so, in the words the Workbench count uses.
  await waitFor(() =>
    assert.equal(
      taskRow("3")
        ?.querySelector('.task-signal[data-signal="attention"]')
        ?.getAttribute("aria-label"),
      t("task.signal.attention"),
    ),
  );
  // The request is in the conversation, where it is answered.
  await waitFor(() => assert.ok(document.getElementById("ui-request-11")));
  // Nothing else points at it: not the title bar, not the Task panel.
  await act(async () =>
    fireEvent.click(document.querySelector(".titlebar-task-panel-toggle")),
  );
  assert.ok(document.querySelector(".task-attention-locator") === null);
  assert.ok(
    screen.queryByRole("button", { name: "Needs your attention" }) === null,
  );
});

test("the Workbench item counts the Tasks waiting for approval, on every page, and none under review", async (ctx) => {
  const request = (requestId) => ({
    requestId,
    runId: "7",
    order: "90",
    redacted: false,
    kind: "permission",
    toolNamespace: "builtin",
    tool: "Bash",
    toolBinding: "builtin:Bash",
    args: "npm test",
    presentation: null,
    availableChoices: ["deny_once", "allow_once"],
    policyGeneration: "1",
    canonicalArgumentsDigest: "digest",
    candidate: null,
    remember: null,
    onceOnly: null,
    reason: null,
    unattendedDeadlineUnixMs: null,
  });
  const app = await renderApp(ctx);
  const workbench = () =>
    screen.getByRole("button", {
      name: (name) =>
        name === t("app.workbench") ||
        name.startsWith(t("app.workbench") + ","),
    });
  const badge = () =>
    workbench().querySelector('[data-badge="approval"]')?.textContent ?? null;
  assert.equal(badge(), null);
  const wait = (task, permissionReviewState) =>
    Object.assign(task, {
      currentRunPhase: "waiting_ui",
      pendingUi: request(`request-${task.id}`),
      permissionReviewState,
    });
  // Under automatic review a request calls for nobody yet. The revision
  // has rendered once its Task shows as working.
  wait(app.snapshot.tasks[1], "reviewing");
  await app.publish();
  await waitFor(() =>
    assert.ok(
      taskRow("5")?.querySelector('.task-signal[data-signal="running"]'),
      "the reviewing Task shows as working",
    ),
  );
  assert.equal(badge(), null);
  wait(app.snapshot.tasks[1], "needs_user");
  await app.publish();
  await waitFor(() => assert.equal(badge(), "1"));
  assert.equal(
    workbench().getAttribute("aria-label"),
    t("navigation.workbench_waiting", { count: 1 }),
  );
  // Seen from a page without the Task list.
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: t("plugins.title") })),
  );
  await waitFor(() =>
    assert.equal(workbench().getAttribute("aria-current"), null),
  );
  wait(app.snapshot.tasks[0], "idle");
  await app.publish();
  await waitFor(() => assert.equal(badge(), "2"));
  // While the session cannot show Host state, it shows none.
  await app.raise("onReady", false);
  await waitFor(() => assert.equal(badge(), null));
  await app.raise("onReady", true);
  await waitFor(() => assert.equal(badge(), "2"));
  // Answered, the requests leave and so does the count.
  for (const task of app.snapshot.tasks)
    Object.assign(task, {
      currentRunPhase: null,
      pendingUi: null,
      permissionReviewState: "idle",
    });
  await app.publish();
  await waitFor(() => assert.equal(badge(), null));
});

const completedTask = (runId) =>
  idleTask("3", "First task", { unreadCompletionRunId: runId });
/** The Task list's reminder of a completion not yet seen. */
const completionShown = (id) =>
  (taskRow(id)?.querySelector('.task-signal[data-signal="completed"]') ??
    null) !== null;

test("a completion shown in the foreground is marked seen once, and its reminder hides", async (ctx) => {
  const app = await renderApp(ctx, {
    tasks: [completedTask("7"), idleTask("5", "Second task")],
  });
  assert.deepEqual(app.sent, [], "nothing marked before the Task shows");
  await openTask(app, "3");
  await waitFor(() =>
    assert.deepEqual(app.sent, [{ taskId: "3", runId: "7" }]),
  );
  await waitFor(() => assert.equal(completionShown("3"), false));
  // Not again for the same completion.
  await app.publish();
  assert.equal(app.sent.length, 1);
});

test("a completion the Host does not mark brings the reminder back", async (ctx) => {
  const app = await renderApp(ctx, {
    tasks: [completedTask("7"), idleTask("5", "Second task")],
    markSeen: async ({ taskId, runId }) => ({ taskId, runId, marked: false }),
  });
  assert.equal(completionShown("3"), true);
  await openTask(app, "3");
  await waitFor(() => assert.equal(app.sent.length, 1));
  await waitFor(() => assert.equal(completionShown("3"), true));
});

test("an answer for an earlier completion leaves the later one's reminder hidden", async (ctx) => {
  const first = deferred();
  const replies = [first.promise];
  const app = await renderApp(ctx, {
    tasks: [completedTask("7"), idleTask("5", "Second task")],
    markSeen: ({ taskId, runId }) =>
      replies.shift() ?? Promise.resolve({ taskId, runId, marked: true }),
  });
  await openTask(app, "3");
  await waitFor(() => assert.equal(app.sent.length, 1));
  // A newer completion of the same Task is seen before the first answers.
  app.snapshot.tasks[0] = completedTask("8");
  await app.publish();
  await waitFor(() => assert.equal(app.sent.length, 2));
  assert.deepEqual(app.sent[1], { taskId: "3", runId: "8" });
  await act(async () =>
    first.resolve({ taskId: "3", runId: "7", marked: false }),
  );
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(completionShown("3"), false);
});

test("a completion is not marked while Settings or search covers it, or the new task's draft shows", async (ctx) => {
  const app = await renderApp(ctx, {
    tasks: [idleTask("3", "First task"), idleTask("5", "Second task")],
  });
  await openTask(app, "3");
  await app.shortcut({ id: "settings.open" });
  await waitFor(() => assert.ok(settingsDialog(), "Settings is shown"));
  app.snapshot.tasks[0] = completedTask("7");
  await app.publish();
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.deepEqual(app.sent, []);
  fireEvent.keyDown(settingsDialog(), { key: "Escape" });
  await waitFor(() =>
    assert.deepEqual(app.sent, [{ taskId: "3", runId: "7" }]),
  );
  app.snapshot.tasks[0] = completedTask("8");
  await keyboard("k");
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  await app.publish();
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(app.sent.length, 1);
  fireEvent.keyDown(screen.getByRole("combobox", { name: t("search.title") }), {
    key: "Escape",
  });
  await waitFor(() => assert.equal(app.sent.length, 2));
  // The new task's draft: the Task that was open is not shown.
  await keyboard("n");
  await waitFor(() =>
    assert.ok(document.querySelector('.workbench-view[data-view="new-task"]')),
  );
  app.snapshot.tasks[0] = completedTask("9");
  await app.publish();
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(app.sent.length, 2);
});

test("a completion is not marked while a Task's delete confirmation covers it", async (ctx) => {
  const app = await renderApp(ctx, {
    tasks: [idleTask("3", "First task"), idleTask("5", "Second task")],
  });
  await openTask(app, "3");
  fireEvent.contextMenu(taskButton("5"));
  fireEvent.click(
    await screen.findByRole("menuitem", {
      name: t("task.delete"),
      exact: true,
    }),
  );
  const confirmation = await screen.findByRole("alertdialog");
  app.snapshot.tasks[0] = completedTask("7");
  await app.publish();
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.deepEqual(app.sent, []);
  fireEvent.click(
    within(confirmation).getByRole("button", { name: t("common.cancel") }),
  );
  await waitFor(() =>
    assert.deepEqual(app.sent, [{ taskId: "3", runId: "7" }]),
  );
});

test("a page reads where the person is in the very render that shows it", async (ctx) => {
  // The schedules page renders again with the App each time search opens
  // and closes over it, and remembers the place its latest render showed.
  // Run now from the render after search closed opens the Task it started
  // only if that render read the place it showed, where the person still
  // is: a read of the place committed before it would be the one with
  // search open, and the person would seem to have moved.
  const app = await renderApp(ctx);
  Object.assign(app.snapshot.capabilities, {
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
  });
  app.snapshot.scheduledTasks = [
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
        modelRef: { sourceId: "custom-1", modelId: "model" },
        sourceGeneration: "1",
        protocol: "openai_chat_completions",
        reasoningEffort: null,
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
  await app.publish();
  const answer = deferred();
  ctx.mock.method(ScheduledTaskRequests.prototype, "runNow", async (id) => {
    await answer.promise;
    return { scheduledTaskId: id, taskId: "9", accepted: true };
  });
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: t("scheduled.title") })),
  );
  await app.publish();
  await screen.findByRole("button", { name: "Run now" });
  await keyboard("k");
  const input = await screen.findByRole("combobox", {
    name: t("search.title"),
  });
  fireEvent.keyDown(input, { key: "Escape" });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  const before = app.refreshes.length;
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: "Run now" })),
  );
  app.snapshot.tasks.push(idleTask("9", "Scheduled run"));
  await act(async () => answer.resolve());
  await waitFor(() => assert.equal(app.refreshes.length, before + 1));
  await app.publish();
  await act(async () => app.refreshes.at(-1).resolve());
  await waitFor(() => assert.ok(openedTask("9"), "Task 9 opened"));
});

test("search opens empty again, however it closed", async (ctx) => {
  const app = await renderApp(ctx);
  const query = () =>
    screen.getByRole("combobox", { name: t("search.title") }).value;
  // Closed by Escape.
  await keyboard("k");
  fireEvent.change(
    await screen.findByRole("combobox", { name: t("search.title") }),
    { target: { value: "second" } },
  );
  await waitFor(() => assert.equal(app.scope().searchQuery, "second"));
  fireEvent.keyDown(screen.getByRole("combobox", { name: t("search.title") }), {
    key: "Escape",
  });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  assert.equal(app.scope().searchQuery, "");
  await keyboard("k");
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  assert.equal(query(), "");
  // Closed by a notification.
  fireEvent.change(screen.getByRole("combobox", { name: t("search.title") }), {
    target: { value: "first" },
  });
  await waitFor(() => assert.equal(app.scope().searchQuery, "first"));
  await app.notify({ generation: "1", taskId: "5" });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  assert.equal(app.scope().searchQuery, "");
  assert.equal(app.scope().searchCursor, null);
  await keyboard("k");
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  assert.equal(query(), "");
});

test("a result that could not open is not still said when search opens again", async (ctx) => {
  const app = await renderApp(ctx);
  app.snapshot.searchIndex = {
    stale: false,
    results: [
      {
        taskId: "5",
        runId: null,
        part: "title",
        kind: "task",
        detail: "Second task",
      },
    ],
    nextCursor: null,
  };
  await keyboard("k");
  fireEvent.change(
    await screen.findByRole("combobox", { name: t("search.title") }),
    { target: { value: "second" } },
  );
  await waitFor(() => assert.equal(app.scope().searchQuery, "second"));
  await app.publish();
  const result = await screen.findByRole("option", { name: /Second task/ });
  await act(async () => {
    app.snapshot.tasks = app.snapshot.tasks.filter((task) => task.id !== "5");
    app.snapshot.searchIndex = { stale: false, results: [], nextCursor: null };
    app.accept();
    fireEvent.click(result);
  });
  await waitFor(() =>
    assert.ok(screen.getByText(t("search.result_unavailable"))),
  );
  fireEvent.keyDown(screen.getByRole("combobox", { name: t("search.title") }), {
    key: "Escape",
  });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  await keyboard("k");
  await waitFor(() => assert.ok(searchDialog(), "Search is shown"));
  assertNotShown(
    screen.queryByText(t("search.result_unavailable")),
    "the earlier result's failure",
  );
});

test("the page already shown keeps a Task waiting to open; another page lets it go", async (ctx) => {
  const app = await renderApp(ctx);
  const workbench = () =>
    screen.getByRole("button", { name: t("app.workbench") });
  // The Workbench, already shown: Task 9 still opens once listed.
  await app.notify({ generation: "1", taskId: "9" });
  await act(async () => fireEvent.click(workbench()));
  app.snapshot.tasks.push(idleTask("9", "Waited task"));
  await app.publish();
  await waitFor(() => assert.ok(openedTask("9"), "Task 9 is open"));
  await act(async () => app.refreshes.at(-1).resolve());
  // Another page lets the wait go: Task 11, listed later, does not open.
  await app.notify({ generation: "1", taskId: "11" });
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: t("plugins.title") })),
  );
  await act(async () => fireEvent.click(workbench()));
  app.snapshot.tasks.push(idleTask("11", "Let go"));
  await app.publish();
  await waitFor(() => assert.ok(taskRow("11"), "Task 11 is listed"));
  assert.equal(openedTask("11"), false);
  assert.ok(openedTask("9"), "Task 9 stays open");
});

test("Cmd+K and Cmd+N wait while a Task is renamed", async (ctx) => {
  const app = await renderApp(ctx);
  await openTask(app, "3");
  await act(async () =>
    fireEvent.click(
      taskRow("3")
        .closest(".task-list-entry")
        .querySelector(".task-list-menu-trigger"),
    ),
  );
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("menuitem", { name: t("task.rename") }),
    ),
  );
  await waitFor(() =>
    assert.ok(screen.getByRole("dialog", { name: t("task.rename_title") })),
  );
  await keyboard("k");
  await keyboard("n");
  assertNotShown(searchDialog(), "Search");
  assert.ok(openedTask("3"), "the Task stays open");
});

test("a notification closes search without giving focus back to what opened it", async (ctx) => {
  const app = await renderApp(ctx);
  const opener = taskButton("3");
  opener.focus();
  await keyboard("k");
  const input = await screen.findByRole("combobox", {
    name: t("search.title"),
  });
  await waitForFocus(input, "the search field");
  await app.notify({ generation: "1", taskId: "5" });
  await waitFor(() => assertNotShown(searchDialog(), "Search"));
  await act(() => new Promise((resolve) => setTimeout(resolve, 50)));
  assert.ok(document.activeElement !== opener, "focus went back to the opener");
});

/** A page of the Host's search, with `taskIds` hits and maybe more. */
function searchPage(taskIds, nextCursor = null, stale = false) {
  return {
    stale,
    results: taskIds.map((taskId) => ({
      taskId,
      runId: null,
      part: "title",
      kind: "task",
      detail: `Hit ${taskId}`,
    })),
    nextCursor,
  };
}
const cursor = (offset) => ({
  revision: "1",
  securityEpoch: "1",
  task: "3",
  run: "0",
  part: "title",
  offset,
});

test("search pages through the Host's results and starts over on a stale page or a new security epoch", async (ctx) => {
  const app = await renderApp(ctx);
  await keyboard("k");
  fireEvent.change(
    await screen.findByRole("combobox", { name: t("search.title") }),
    { target: { value: "task" } },
  );
  await waitFor(() => assert.equal(app.scope().searchQuery, "task"));
  // A page with more after it.
  app.snapshot.searchIndex = searchPage(["5"], cursor("1"));
  await app.publish();
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("button", { name: t("search.more") }),
    ),
  );
  assert.deepEqual(app.scope().searchCursor, cursor("1"));
  // The next page, and back to the first.
  app.snapshot.searchIndex = searchPage(["3"]);
  await app.publish();
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("button", { name: t("search.first") }),
    ),
  );
  assert.equal(app.scope().searchCursor, null);
  // A page with no hit of its own goes on to the next by itself.
  app.snapshot.searchIndex = searchPage([], cursor("2"));
  await app.publish();
  await waitFor(() => assert.deepEqual(app.scope().searchCursor, cursor("2")));
  // A stale page starts over.
  app.snapshot.searchIndex = searchPage([], null, true);
  await app.publish();
  await waitFor(() => assert.equal(app.scope().searchCursor, null));
  // So does a new security epoch.
  app.snapshot.searchIndex = searchPage(["5"], cursor("3"));
  await app.publish();
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("button", { name: t("search.more") }),
    ),
  );
  assert.deepEqual(app.scope().searchCursor, cursor("3"));
  await app.raise("onSecurityInvalidated", "2", "1");
  await waitFor(() => assert.equal(app.scope().searchCursor, null));
  assert.equal(app.scope().searchQuery, "task", "the query stays");
});

test("the query goes to the Host only after a pause in the typing", async (ctx) => {
  const app = await renderApp(ctx);
  await keyboard("k");
  const input = await screen.findByRole("combobox", {
    name: t("search.title"),
  });
  fireEvent.change(input, { target: { value: "sec" } });
  await act(() => new Promise((resolve) => setTimeout(resolve, 60)));
  // Typing on within the pause starts it again.
  fireEvent.change(input, { target: { value: "second" } });
  await act(() => new Promise((resolve) => setTimeout(resolve, 60)));
  assert.equal(app.scope().searchQuery, "", "sent before the pause");
  await waitFor(() => assert.equal(app.scope().searchQuery, "second"));
});

test("a result whose Task the next view drops, as it is chosen, says so", async (ctx) => {
  const app = await renderApp(ctx);
  app.snapshot.searchIndex = searchPage(["5"]);
  await keyboard("k");
  fireEvent.change(
    await screen.findByRole("combobox", { name: t("search.title") }),
    { target: { value: "second" } },
  );
  await waitFor(() => assert.equal(app.scope().searchQuery, "second"));
  await app.publish();
  const result = await screen.findByRole("option", { name: /Second task/ });
  // Chosen while still listed; the view accepted right after drops it.
  await act(async () => {
    fireEvent.click(result);
    app.snapshot.tasks = app.snapshot.tasks.filter((task) => task.id !== "5");
    app.snapshot.searchIndex = searchPage([]);
    app.accept();
  });
  await waitFor(() =>
    assert.ok(screen.getByText(t("search.result_unavailable"))),
  );
  assert.ok(searchDialog(), "search stays open");
  assert.equal(openedTask("5"), false);
});

test("only the page the search asked for shows and opens", async (ctx) => {
  const app = await renderApp(ctx);
  app.snapshot.searchIndex = searchPage(["5"], cursor("1"));
  await keyboard("k");
  fireEvent.change(
    await screen.findByRole("combobox", { name: t("search.title") }),
    { target: { value: "task" } },
  );
  await waitFor(() => assert.equal(app.scope().searchQuery, "task"));
  await app.publish();
  await screen.findByRole("option", { name: /Second task/ });
  // On to the next page: the first page's results go while it loads.
  await act(async () =>
    fireEvent.click(screen.getByRole("button", { name: t("search.more") })),
  );
  assert.equal(
    screen.queryAllByRole("option").length,
    0,
    "the earlier page's results still show",
  );
  assert.ok(screen.getByText(t("search.loading")));
  // Back to the first page; a result of it chosen just as a view for
  // another page is accepted is not opened.
  app.snapshot.searchIndex = searchPage(["3"]);
  await app.publish();
  await act(async () =>
    fireEvent.click(
      await screen.findByRole("button", { name: t("search.first") }),
    ),
  );
  app.snapshot.searchIndex = searchPage(["5"], cursor("1"));
  await app.publish();
  const result = await screen.findByRole("option", { name: /Second task/ });
  await act(async () => {
    fireEvent.click(screen.getByRole("button", { name: t("search.more") }));
    const view = productStateFixture(app.snapshot, {
      ...app.scope(),
      searchCursor: cursor("1"),
    });
    app.snapshot.revision = String(BigInt(app.snapshot.revision) + 1n);
    app.deliver(view);
    fireEvent.click(result);
  });
  await waitFor(() =>
    assert.ok(screen.getByText(t("search.result_unavailable"))),
  );
  assert.equal(openedTask("5"), false);
});

test("a mark the Host fails brings the reminder back; showing the Task again tries again", async (ctx) => {
  let replies = 0;
  const app = await renderApp(ctx, {
    tasks: [completedTask("7"), idleTask("5", "Second task")],
    markSeen: async ({ taskId, runId }) => {
      replies++;
      if (replies === 1) throw new Error("the Host could not mark it");
      return { taskId, runId, marked: true };
    },
  });
  await openTask(app, "3");
  await waitFor(() => assert.equal(app.sent.length, 1));
  await waitFor(() => assert.equal(completionShown("3"), true));
  // Covered by Settings and shown again: marked again, hidden meanwhile.
  await app.shortcut({ id: "settings.open" });
  await waitFor(() => assert.ok(settingsDialog(), "Settings is shown"));
  fireEvent.keyDown(settingsDialog(), { key: "Escape" });
  await waitFor(() => assert.equal(app.sent.length, 2));
  assert.deepEqual(app.sent[1], { taskId: "3", runId: "7" });
  await waitFor(() => assert.equal(completionShown("3"), false));
});

test("an answer about an acknowledgement that ended changes nothing, even for the same completion", async (ctx) => {
  const answers = [deferred(), deferred()];
  const app = await renderApp(ctx, {
    tasks: [completedTask("7"), idleTask("5", "Second task")],
    markSeen: () => answers[app.sent.length - 1].promise,
  });
  await openTask(app, "3");
  await waitFor(() => assert.equal(app.sent.length, 1));
  // Covered and shown again while the first is unanswered: asked again.
  await app.shortcut({ id: "settings.open" });
  await waitFor(() => assert.ok(settingsDialog(), "Settings is shown"));
  fireEvent.keyDown(settingsDialog(), { key: "Escape" });
  await waitFor(() => assert.equal(app.sent.length, 2));
  // The first answer, about the acknowledgement that ended, says no.
  await act(async () =>
    answers[0].resolve({ taskId: "3", runId: "7", marked: false }),
  );
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(completionShown("3"), false);
  await act(async () =>
    answers[1].resolve({ taskId: "3", runId: "7", marked: true }),
  );
  await act(() => new Promise((resolve) => setTimeout(resolve, 20)));
  assert.equal(completionShown("3"), false);
});
