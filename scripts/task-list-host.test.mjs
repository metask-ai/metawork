import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The Task list's commands as the whole App runs them (features/tasks):
// rename, archive and restore, delete, a Task's pin, and the recovery of
// the Task history store, with what each holds under `task:<id>`.
// The AppConnection never talks to a Host: the test raises its
// callbacks, so a snapshot, a new generation and each wait for a committed
// view happen where the test says. The `metawork.tasks` commands are
// answered at the client's native bridge, by command name, the same however
// the client sends them.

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
const { BridgeCommandTimeoutError } = await vite.ssrLoadModule(
  "/src/services/command-timeout.ts",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { TaskListProvider, useTaskList } = await vite.ssrLoadModule(
  "/src/features/tasks/hooks/task-list.ts",
);
const { TaskHistoryRecovery } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskHistoryRecovery.tsx",
);
const { feedbackWriter } = await vite.ssrLoadModule(
  "/src/stores/feedback-writer.ts",
);
const { feedbackStore } = await vite.ssrLoadModule("/src/stores/feedback.ts");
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
  rename: "metawork.tasks.rename",
  archive: "metawork.tasks.archive",
  delete: "metawork.tasks.delete",
  setPinned: "metawork.tasks.setPinned",
  setProject: "metawork.tasks.setProject",
  recoverHistory: "metawork.tasks.recoverHistory",
  stop: "metawork.tasks.stop",
  selectModel: "metawork.tasks.selectModel",
  compact: "metawork.tasks.compact",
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
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, the whole document and React's fibers
 * included, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

function assertShown(element, what) {
  assert.ok(element !== null, `${what} is not shown`);
}

/**
 * The whole App over an AppConnection the test drives, in generation "1".
 * The Host lists two open Tasks, "3" (Archive target) and "5" (Second
 * task), and an archived one, "4" (Earlier archive). `refreshes` holds each
 * wait for a committed view, which the test ends; `sent` records the Task
 * commands the bridge was given. Each command is answered by a deferred
 * the test settles, the latest of a name through `answer` or `fail`.
 * Task 3 has no Run, unless `running` keeps the fixture's running one.
 * `setup` changes the Host's snapshot first.
 */
async function renderApp(ctx, { setup = () => {}, running = false } = {}) {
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
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: (callback) => {
      shortcut = callback;
      return () => {};
    },
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onFileDrop: () => () => {},
  }))
    ctx.mock.method(BridgeClient.prototype, name, fn);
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
  const runningTask = structuredClone(task);
  Object.assign(task, {
    title: "Archive target",
    currentRunId: "0",
    currentRunPhase: null,
    activeOperation: null,
    inputReady: true,
    runs: [],
  });
  snapshot.tasks.push(
    {
      ...structuredClone(task),
      id: "5",
      title: "Second task",
      recentOrder: "2",
    },
    {
      ...structuredClone(task),
      id: "4",
      title: "Earlier archive",
      archived: true,
    },
  );
  snapshot.workspaces[0].signals.running = 0;
  if (running)
    Object.assign(task, {
      currentRunId: runningTask.currentRunId,
      currentRunPhase: runningTask.currentRunPhase,
      activeOperation: runningTask.activeOperation,
      inputReady: runningTask.inputReady,
      runs: runningTask.runs,
    });
  setup(snapshot);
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
  await waitFor(() => assert.equal(taskRows("3").length > 0, true));
  const named = (name) => sent.filter(([sentName]) => sentName === name);
  return {
    user: userEvent.setup({ document }),
    snapshot,
    sent,
    refreshes,
    raise,
    publish,
    connect,
    named,
    /** The answer to the latest command of `name`, for the test to settle. */
    reply(name) {
      const found = answers.filter(([answered]) => answered === name).at(-1);
      assert.ok(found, `${name} was sent`);
      return found[1];
    },
    /**
     * Settles the answer to the latest command of `name` with `value`, and
     * lets what follows it run.
     */
    answer: (name, value) =>
      act(async () => {
        const found = answers.filter(([answered]) => answered === name).at(-1);
        found[1].resolve(value);
        await settled();
      }),
    /** Fails the answer to the latest command of `name` with `error`. */
    fail: (name, error) =>
      act(async () => {
        const found = answers.filter(([answered]) => answered === name).at(-1);
        found[1].reject(error);
        await settled();
      }),
    /** Waits until `count` waits for a committed view were asked for. */
    refreshed: (count) => waitFor(() => assert.equal(refreshes.length, count)),
    /** Ends the wait for a committed view `index`. */
    viewRead: (index) => act(async () => refreshes[index].resolve()),
    async openArchives() {
      await act(async () => shortcut({ id: "settings.open" }));
      fireEvent.click(
        await screen.findByRole("link", { name: t("settings.archived_tasks") }),
      );
      await screen.findByRole("heading", {
        name: t("settings.archived_tasks"),
      });
    },
  };
}

/** A few turns of the event loop, for an answer's continuation to run. */
const settled = () => new Promise((resolve) => setTimeout(resolve, 20));

function taskRows(id) {
  return document.querySelectorAll(`.task-list [data-task-id="${id}"]`);
}

function expectCurrentRow(row) {
  const current = document.querySelectorAll('.task-list [aria-current="page"]');
  assert.equal(current.length, row ? 1 : 0);
  if (row) assert.ok(current[0] === row);
}

test("each sidebar group toggles from its label, chevron and keyboard", async (ctx) => {
  const { user } = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.tasks[0].pinned = true;
    },
  });
  for (const group of ["pinned", "projects", "recent"]) {
    const toggle = screen.getByRole("button", {
      name: t(`task.collapse_${group}`),
    });
    const items = document.getElementById(toggle.getAttribute("aria-controls"));
    const label = screen.getByText(t(`task.${group}`), { selector: "button" });
    assert.ok(label === toggle);
    await user.click(label);
    assert.equal(toggle.getAttribute("aria-expanded"), "false");
    assert.equal(items.getAttribute("aria-hidden"), "true");
    await user.click(toggle.querySelector("svg"));
    assert.equal(toggle.getAttribute("aria-expanded"), "true");
    assert.equal(items.getAttribute("aria-hidden"), "false");
    toggle.focus();
    await user.keyboard("{Enter}");
    assert.equal(toggle.getAttribute("aria-expanded"), "false");
    await user.keyboard(" ");
    assert.equal(toggle.getAttribute("aria-expanded"), "true");
  }
});

test("only the chosen task entry is current, with a visible fallback while folded", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.tasks[0].pinned = true;
    },
  });
  const [pinned, project, recent] = taskRows("3");
  const toggle = (key) =>
    fireEvent.click(screen.getByRole("button", { name: t(key) }));
  fireEvent.click(recent);
  await app.publish();
  expectCurrentRow(recent);
  toggle("task.collapse_recent");
  expectCurrentRow(pinned);
  toggle("task.collapse_pinned");
  expectCurrentRow(project);
  toggle("task.collapse_projects");
  expectCurrentRow(null);
  toggle("task.expand_projects");
  toggle("task.expand_pinned");
  toggle("task.expand_recent");
  expectCurrentRow(recent);

  project.focus();
  await app.user.keyboard("{Enter}");
  expectCurrentRow(project);
  const heading = document.querySelector(".task-project-heading");
  fireEvent.click(heading);
  expectCurrentRow(pinned);
  fireEvent.click(heading);
  expectCurrentRow(project);
  fireEvent.click(pinned);
  expectCurrentRow(pinned);
  fireEvent.click(taskRows("5")[0]);
  await app.publish();
  expectCurrentRow(taskRows("5")[0]);
});

test("a pinned project's task follows the pinned group and only its menu opener expands", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.workspaces[0].projectPinned = true;
    },
  });
  const [project, recent] = taskRows("3");
  fireEvent.click(project);
  await app.publish();
  fireEvent.click(
    screen.getByRole("button", { name: t("task.collapse_projects") }),
  );
  expectCurrentRow(project);
  fireEvent.click(
    screen.getByRole("button", { name: t("task.collapse_pinned") }),
  );
  expectCurrentRow(recent);
  fireEvent.click(
    screen.getByRole("button", { name: t("task.expand_pinned") }),
  );
  expectCurrentRow(project);

  fireEvent.contextMenu(recent);
  await screen.findByRole("menu");
  assert.equal(recent.getAttribute("aria-expanded"), "true");
  assert.equal(project.getAttribute("aria-expanded"), "false");
  expectCurrentRow(project);
});

/** Chooses `item` in a Task's menu, without opening the Task. */
async function chooseFromMenu(user, id, item) {
  const row = taskRows(id)[0];
  assert.ok(row, `Task ${id} is listed`);
  fireEvent.contextMenu(row);
  await user.click(
    await screen.findByRole("menuitem", { name: item, exact: true }),
  );
}

const renameDialog = () =>
  screen.queryByRole("dialog", { name: t("task.rename_title") });

/** Opens the rename of Task `id` and asks for `title`. */
async function rename(user, id, title) {
  await chooseFromMenu(user, id, t("task.rename"));
  const input = await waitFor(() => {
    const dialog = renameDialog();
    assertShown(dialog, "the rename dialog");
    return within(dialog).getByRole("textbox", { name: t("task.rename_name") });
  });
  await user.clear(input);
  await user.type(input, title);
  fireEvent.click(
    within(renameDialog()).getByRole("button", { name: t("common.save") }),
  );
}

const deleteDialog = () => screen.queryByRole("alertdialog");

/** Opens the deletion of Task `id` and confirms it. */
async function confirmDeletion(user, id) {
  await chooseFromMenu(user, id, t("task.delete"));
  const dialog = await waitFor(() => {
    const found = deleteDialog();
    assertShown(found, "the delete confirmation");
    return found;
  });
  fireEvent.click(
    within(dialog).getByRole("button", { name: t("task.delete") }),
  );
}

/**
 * Whether a Task's menu offers its rename, archive and deletion, and its
 * quick archive: `true` where the entry is unavailable. Closes the menu.
 */
async function heldEntries(user, id) {
  const row = taskRows(id)[0];
  assert.ok(row, `Task ${id} is listed`);
  const quickArchive = row.parentElement.querySelector(
    ".task-list-archive-trigger",
  ).disabled;
  fireEvent.contextMenu(row);
  const unavailable = async (name) =>
    (await screen.findByRole("menuitem", { name, exact: true })).getAttribute(
      "aria-disabled",
    ) === "true";
  const entries = {
    rename: await unavailable(t("task.rename")),
    archive: await unavailable(t("task.archive")),
    delete: await unavailable(t("task.delete")),
    pin: await unavailable(t("task.pin")),
    quickArchive,
  };
  await user.keyboard("{Escape}");
  await waitFor(() =>
    assertNotShown(screen.queryByRole("menu"), "the Task's menu"),
  );
  return entries;
}

const noticeText = () =>
  document.querySelector(".archive-notice p")?.textContent ?? null;

function archivedRow(id) {
  const row = document.querySelector(`[data-archived-task-id="${id}"]`);
  assertShown(row, `archived Task ${id}`);
  return within(row);
}

// Rename: the dialog belongs to one Task's rename. The command holds the
// Task, `task:<id>`, through the committed view it waits for.

test("a rename closes its dialog when the Host renames, before the view is read, and holds the Task until it is", async (ctx) => {
  const app = await renderApp(ctx);
  await rename(app.user, "3", "Renamed");
  await waitFor(() => assert.equal(app.named(command.rename).length, 1));
  assert.deepEqual(app.named(command.rename)[0][1], {
    taskId: "3",
    title: "Renamed",
  });
  await waitFor(() =>
    assert.equal(
      within(renameDialog()).getByRole("textbox").disabled,
      true,
      "the pending rename is not edited",
    ),
  );

  await app.answer(command.rename, { taskId: "3", renamed: true });
  await app.refreshed(1);
  await waitFor(() => assertNotShown(renameDialog(), "the rename dialog"));
  // Held until the view is read: another operation on the Task is not sent,
  // one on another Task is.
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await chooseFromMenu(app.user, "5", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  assert.equal(app.named(command.archive)[0][1].taskId, "5");

  await app.viewRead(0);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 2));
  assert.equal(app.named(command.archive)[1][1].taskId, "3");
});

test("a rename the Host refuses is explained after the view is read, with the draft kept", async (ctx) => {
  const app = await renderApp(ctx);
  await rename(app.user, "3", "Refused name");
  await waitFor(() => assert.equal(app.named(command.rename).length, 1));
  await app.fail(command.rename, new Error("rename refused"));
  await app.refreshed(1);
  assertNotShown(
    within(renameDialog()).queryByRole("alert"),
    "the rename failure",
  );

  await app.viewRead(0);
  await waitFor(() =>
    assert.equal(
      within(renameDialog()).getByRole("alert").textContent,
      t("task.rename_failed"),
    ),
  );
  const input = within(renameDialog()).getByRole("textbox");
  assert.equal(input.value, "Refused name");
  assert.equal(input.disabled, false);
});

// Archive and restore.

test("an archive shows its notice once the view it waits for is read; the Task is held until then", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  assert.deepEqual(app.named(command.archive)[0][1], {
    taskId: "3",
    archived: true,
  });
  app.snapshot.tasks.find((task) => task.id === "3").archived = true;
  await app.answer(command.archive, { taskId: "3", archived: true });
  await app.refreshed(1);
  assert.equal(noticeText(), null);
  // The Task is held: its deletion is not offered.
  assert.equal((await heldEntries(app.user, "3")).delete, true);

  await app.publish();
  await app.viewRead(0);
  await waitFor(() => assert.equal(noticeText(), t("archive.success")));
  assert.equal(
    screen.getByRole("button", { name: t("archive.undo") }).disabled,
    false,
  );
});

test("an archive the Host refuses shows its failure before the view is read", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  await app.fail(command.archive, new Error("archive refused"));
  await app.refreshed(1);
  await waitFor(() => assert.equal(noticeText(), t("task.archive_failed")));
  await app.viewRead(0);
  assert.equal(taskRows("3").length > 0, true);
});

test("a restore holds its archived row until the view is read, then explains a failure there", async (ctx) => {
  const app = await renderApp(ctx);
  await app.openArchives();
  fireEvent.click(
    archivedRow("4").getByRole("button", { name: t("task.restore") }),
  );
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  assert.deepEqual(app.named(command.archive)[0][1], {
    taskId: "4",
    archived: false,
  });
  await waitFor(() =>
    assert.equal(
      archivedRow("4").getByRole("button", { name: t("task.restore") })
        .disabled,
      true,
    ),
  );
  await app.fail(command.archive, new Error("restore refused"));
  await app.refreshed(1);
  assertNotShown(archivedRow("4").queryByRole("alert"), "the restore failure");
  assert.equal(
    archivedRow("4").getByRole("button", { name: t("task.restore") }).disabled,
    true,
  );

  await app.viewRead(0);
  await waitFor(() =>
    assert.equal(
      archivedRow("4").getByRole("alert").textContent,
      t("task.restore_failed"),
    ),
  );
  assert.equal(
    archivedRow("4").getByRole("button", { name: t("task.restore") }).disabled,
    false,
  );
});

test("a restore whose answer is lost reads the view, does not resend, and says it is unconfirmed while the Task stays archived", async (ctx) => {
  const app = await renderApp(ctx);
  await app.openArchives();
  fireEvent.click(
    archivedRow("4").getByRole("button", { name: t("task.restore") }),
  );
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  await app.fail(
    command.archive,
    new BridgeCommandTimeoutError(command.archive, 1),
  );
  await app.refreshed(1);
  await app.viewRead(0);
  await waitFor(() =>
    assert.equal(
      archivedRow("4").getByRole("alert").textContent,
      t("task.archive_unconfirmed"),
    ),
  );
  assert.equal(app.named(command.archive).length, 1);
});

// Delete.

test("a deletion closes its confirmation when the Host accepts, before the view is read, and holds the Task until it is", async (ctx) => {
  const app = await renderApp(ctx);
  await confirmDeletion(app.user, "3");
  await waitFor(() => assert.equal(app.named(command.delete).length, 1));
  assert.deepEqual(app.named(command.delete)[0][1], { taskId: "3" });
  // In flight, the confirmation's Delete waits.
  await waitFor(() =>
    assert.equal(
      within(deleteDialog()).getByRole("button", { name: t("task.delete") })
        .disabled,
      true,
    ),
  );
  await app.answer(command.delete, { taskId: "3", deleting: true });
  await app.refreshed(1);
  await waitFor(() => assertNotShown(deleteDialog(), "the confirmation"));
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);

  await app.viewRead(0);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
});

test("a deletion the Host refuses is explained in its confirmation after the view is read", async (ctx) => {
  const app = await renderApp(ctx);
  await confirmDeletion(app.user, "3");
  await waitFor(() => assert.equal(app.named(command.delete).length, 1));
  await app.fail(command.delete, new Error("delete refused"));
  await app.refreshed(1);
  assertNotShown(within(deleteDialog()).queryByRole("alert"), "the failure");
  await app.viewRead(0);
  await waitFor(() =>
    assert.equal(
      within(deleteDialog()).getByRole("alert").textContent,
      t("task.delete_failed"),
    ),
  );
});

// What "timed-out mutations resync from Host state without automatic
// replay" read in App.tsx's source, as behavior: a deletion whose answer
// is lost reads the Host's view and is not sent again.
test("a deletion whose answer is lost reads the view, does not resend, and says it is unconfirmed", async (ctx) => {
  const app = await renderApp(ctx);
  await confirmDeletion(app.user, "3");
  await waitFor(() => assert.equal(app.named(command.delete).length, 1));
  await app.fail(
    command.delete,
    new BridgeCommandTimeoutError(command.delete, 1),
  );
  await app.refreshed(1);
  await app.viewRead(0);
  await waitFor(() =>
    assert.equal(
      within(deleteDialog()).getByRole("alert").textContent,
      t("task.delete_unconfirmed"),
    ),
  );
  assert.equal(app.named(command.delete).length, 1);
});

const sharedCopy = (refused = null) => ({
  published: true,
  archiving: false,
  deletionHeld: false,
  refused,
});

test("a deletion another application is in the way of says that, not that it should be tried again", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (snapshot) =>
      Object.assign(snapshot.tasks[0], { sharedCopy: sharedCopy() }),
  });
  await confirmDeletion(app.user, "3");
  await waitFor(() => assert.equal(app.named(command.delete).length, 1));
  await app.fail(command.delete, new Error("TaskBusy"));
  await app.refreshed(1);
  app.snapshot.tasks[0].sharedCopy = sharedCopy({
    change: "delete",
    why: "in_use",
  });
  await app.publish();
  await app.viewRead(0);
  await waitFor(() =>
    assert.deepEqual(
      within(deleteDialog())
        .getAllByRole("alert")
        .map((alert) => alert.textContent),
      [t("task.shared_delete.in_use")],
    ),
  );
});

test("a deletion that was taken on and came to nothing is asked about again, with the reason", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (snapshot) =>
      Object.assign(snapshot.tasks[0], {
        sharedCopy: sharedCopy({ change: "delete", why: "busy" }),
      }),
  });
  await confirmDeletion(app.user, "3");
  await waitFor(() => assert.equal(app.named(command.delete).length, 1));
  await app.answer(command.delete, { taskId: "3", deleting: true });
  await app.refreshed(1);
  // The view on screen is the one from before.
  await waitFor(() => assertNotShown(deleteDialog(), "the confirmation"));
  const task = app.snapshot.tasks[0];
  Object.assign(task, {
    deletionStatus: "deleting",
    sharedCopy: sharedCopy(),
  });
  await app.publish();
  await app.viewRead(0);
  assertNotShown(deleteDialog(), "the confirmation");
  Object.assign(task, {
    deletionStatus: "idle",
    sharedCopy: sharedCopy({ change: "delete", why: "content_changed" }),
  });
  await app.publish();
  await waitFor(() =>
    assert.equal(
      within(deleteDialog()).getByRole("alert").textContent,
      t("task.shared_delete.content_changed"),
    ),
  );
  // Once: closed, it stays closed.
  fireEvent.click(
    within(deleteDialog()).getByRole("button", { name: t("common.cancel") }),
  );
  await app.publish();
  await waitFor(() => assertNotShown(deleteDialog(), "the confirmation"));
});

test("a Task another application has offers no deletion, as no rename and no archive", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (snapshot) =>
      Object.assign(snapshot.tasks[0], {
        sharedCopy: sharedCopy(),
        rowSharing: { state: "held_idle", product: "metacodes" },
      }),
  });
  const entries = await heldEntries(app.user, "3");
  assert.deepEqual(
    [entries.rename, entries.archive, entries.delete],
    [true, true, true],
  );
});

// A held Task's rename, archive and deletion are unavailable while they
// would do nothing, in its menu and its quick archive alike; another
// Task's are not, nor the Task's pin, which is not held.

test("a Task held by an operation offers no rename, archive or deletion until the view is read; another Task's stay offered", async (ctx) => {
  const app = await renderApp(ctx);
  const free = {
    rename: false,
    archive: false,
    delete: false,
    pin: false,
    quickArchive: false,
  };
  assert.deepEqual(await heldEntries(app.user, "3"), free);
  await rename(app.user, "3", "Held");
  await waitFor(() => assert.equal(app.named(command.rename).length, 1));
  await app.answer(command.rename, { taskId: "3", renamed: true });
  await app.refreshed(1);
  await waitFor(() => assertNotShown(renameDialog(), "the rename dialog"));
  assert.deepEqual(await heldEntries(app.user, "3"), {
    rename: true,
    archive: true,
    delete: true,
    pin: false,
    quickArchive: true,
  });
  assert.deepEqual(await heldEntries(app.user, "5"), free);
  await app.viewRead(0);
  await waitFor(async () =>
    assert.deepEqual(await heldEntries(app.user, "3"), free),
  );
});

test("a new generation offers a held Task's entries again at once", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  assert.equal((await heldEntries(app.user, "3")).archive, true);
  // The older generation's archive never answers.
  await app.connect("2");
  await waitFor(() => assert.equal(taskRows("3").length > 0, true));
  assert.equal((await heldEntries(app.user, "3")).archive, false);
});

// The Task's other operations, whichever feature starts them, wait while
// one holds `task:<id>`: the Composer's /compact while a rename does, and
// the Task list's archive while the Task's model choice does.

/** Whether the Composer offers /compact for the Task it writes to. */
async function compactDisabled() {
  const input = document.querySelector(".ai-composer textarea");
  assert.ok(input, "the Composer is shown");
  fireEvent.change(input, { target: { value: "/compact" } });
  const option = await screen.findByRole("option", {
    name: /Compact context/,
  });
  const disabled = option.getAttribute("aria-disabled") === "true";
  fireEvent.change(input, { target: { value: "" } });
  return disabled;
}

test("a rename holds its Task's other mutations until the view is read: the Composer's /compact waits", async (ctx) => {
  const app = await renderApp(ctx, { setup: compactableTask });
  // Opening the Task scopes the next view to it.
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  assert.equal(await compactDisabled(), false);
  // Opening the Task and its Composer wait for views of their own: end
  // them, and count the rename's from here.
  await act(async () => {
    for (const gate of app.refreshes) gate.resolve();
  });
  const before = app.refreshes.length;
  await rename(app.user, "3", "Held");
  await waitFor(() => assert.equal(app.named(command.rename).length, 1));
  await app.answer(command.rename, { taskId: "3", renamed: true });
  await waitFor(() => assert.ok(app.refreshes.length > before));
  await waitFor(() => assertNotShown(renameDialog(), "the rename dialog"));
  assert.equal(await compactDisabled(), true);
  await act(async () => {
    for (const gate of app.refreshes.slice(before)) gate.resolve();
  });
  await waitFor(async () => assert.equal(await compactDisabled(), false));
});

test("a model choice holds its Task until the view is read: its archive waits", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      const provider = snapshot.models.providers[0];
      provider.models.push({
        ...provider.models[0],
        id: "second-model",
        displayName: "Second model",
      });
    },
  });
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  await app.user.click(screen.getByRole("combobox", { name: "Model" }));
  await app.user.click(
    await screen.findByRole("option", { name: "Second model", exact: true }),
  );
  await waitFor(() => assert.equal(app.named(command.selectModel).length, 1));
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);
  await app.answer(command.selectModel, {
    accepted: true,
    taskId: "3",
    selectionRevision: "2",
    reason: null,
  });
  await app.refreshed(1);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);
  await app.viewRead(0);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
});

// A new generation.

test("a new generation closes the rename and delete dialogs and the archive notice, clears the archived rows' errors, and frees the Task", async (ctx) => {
  const app = await renderApp(ctx);
  // An archived row's error.
  await app.openArchives();
  fireEvent.click(
    archivedRow("4").getByRole("button", { name: t("task.restore") }),
  );
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  await app.fail(command.archive, new Error("restore refused"));
  await app.refreshed(1);
  await app.viewRead(0);
  await waitFor(() => assertShown(archivedRow("4").queryByRole("alert"), "x"));
  fireEvent.click(screen.getByRole("button", { name: t("settings.back") }));
  await waitFor(() =>
    assertNotShown(
      document.querySelector('[data-archived-task-id="4"]'),
      "Settings",
    ),
  );
  // An archive notice.
  await chooseFromMenu(app.user, "5", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 2));
  await app.fail(command.archive, new Error("archive refused"));
  await app.refreshed(2);
  await app.viewRead(1);
  await waitFor(() => assert.equal(noticeText(), t("task.archive_failed")));
  // A rename in flight, and its dialog.
  await rename(app.user, "3", "In flight");
  await waitFor(() => assert.equal(app.named(command.rename).length, 1));

  await app.connect("2");
  await waitFor(() => assert.equal(taskRows("3").length > 0, true));
  assertNotShown(renameDialog(), "the rename dialog");
  assert.equal(noticeText(), null);
  // The Task is free in the new generation.
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 3));
  assert.equal(app.named(command.archive)[2][1].taskId, "3");
  await app.openArchives();
  assertNotShown(archivedRow("4").queryByRole("alert"), "the restore failure");
});

test("a new generation closes the delete confirmation", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.delete"));
  await waitFor(() => assertShown(deleteDialog(), "the confirmation"));
  await app.connect("2");
  await waitFor(() => assertNotShown(deleteDialog(), "the confirmation"));
});

// A Task's pin: its result shows before the view is read, a failure after.

test("a pin the Host does not apply shows its failure before the view is read; one that fails, after", async (ctx) => {
  const app = await renderApp(ctx);
  // The feedback shows under the Task's entry in Recent.
  const failure = () =>
    within(
      document
        .querySelector('.task-list [data-task-recent="true"][data-task-id="3"]')
        .closest(".task-list-entry"),
    ).queryByText(t("task.pin_failed"));
  await chooseFromMenu(app.user, "3", t("task.pin"));
  await waitFor(() => assert.equal(app.named(command.setPinned).length, 1));
  assert.deepEqual(app.named(command.setPinned)[0][1], {
    taskId: "3",
    pinned: true,
  });
  await app.answer(command.setPinned, {
    applied: false,
    taskId: "3",
    pinned: null,
    reason: "task_unavailable",
  });
  await app.refreshed(1);
  await waitFor(() => assertShown(failure(), "the pin failure"));
  await app.viewRead(0);

  await chooseFromMenu(app.user, "3", t("task.pin"));
  await waitFor(() => assert.equal(app.named(command.setPinned).length, 2));
  await waitFor(() => assertNotShown(failure(), "the earlier pin failure"));
  await app.fail(command.setPinned, new Error("pin failed"));
  await app.refreshed(2);
  assertNotShown(failure(), "the pin failure before the view is read");
  await app.viewRead(1);
  await waitFor(() => assertShown(failure(), "the pin failure"));
});

// The recovery of the Task history store.

test("a damaged Task history offers recovery with the revision it shows and reads no view; a degraded one offers nothing", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.capabilities.taskHistoryPersistenceHealth = "read_failed";
      snapshot.capabilities.taskHistoryRecoveryAvailable = true;
    },
  });
  const notice = document.querySelector(".task-persistence-error");
  assertShown(notice, "the Task history notice");
  const confirm = async () => {
    fireEvent.click(
      within(document.querySelector(".task-persistence-error")).getByRole(
        "button",
        { name: t("persistence.recovery.action") },
      ),
    );
    const dialog = await waitFor(() => {
      const found = deleteDialog();
      assertShown(found, "the recovery confirmation");
      return found;
    });
    fireEvent.click(
      within(dialog).getByRole("button", {
        name: t("persistence.recovery.confirm"),
      }),
    );
  };
  await confirm();
  await waitFor(() =>
    assert.equal(app.named(command.recoverHistory).length, 1),
  );
  assert.deepEqual(app.named(command.recoverHistory)[0][1], {
    expectedRevision: app.snapshot.revision,
  });
  // The history may read again by then: nothing is replaced, and a restart
  // brings the Tasks back.
  await app.answer(command.recoverHistory, { outcome: "readable" });
  await waitFor(() =>
    assertShown(
      screen.queryByText(t("persistence.recovery.readable")),
      "that the history can be read again",
    ),
  );
  // The confirmation stays open over the notice: confirm there again.
  await waitFor(() =>
    assert.equal(
      within(deleteDialog()).getByRole("button", {
        name: t("persistence.recovery.confirm"),
      }).disabled,
      false,
    ),
  );
  fireEvent.click(
    within(deleteDialog()).getByRole("button", {
      name: t("persistence.recovery.confirm"),
    }),
  );
  await waitFor(() =>
    assert.equal(app.named(command.recoverHistory).length, 2),
  );
  await app.answer(command.recoverHistory, { outcome: "recovered" });
  await waitFor(() => assertNotShown(deleteDialog(), "the confirmation"));
  assert.equal(app.refreshes.length, 0);

  app.snapshot.capabilities.taskHistoryPersistenceHealth = "degraded";
  await app.publish();
  await waitFor(() =>
    assertNotShown(
      document.querySelector(".task-persistence-error"),
      "the Task history notice",
    ),
  );
});

test("a Task history that could not be read asks for a restart first, and offers to give it up only after another such start", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.capabilities.taskHistoryPersistenceHealth = "read_failed";
      snapshot.capabilities.taskHistoryRecoveryAvailable = false;
    },
  });
  const notice = () => document.querySelector(".task-persistence-error");
  const says = (id) =>
    waitFor(() =>
      assert.equal(notice()?.querySelector("span")?.textContent, t(id)),
    );
  const dialogSays = async (id) => {
    fireEvent.click(within(notice()).getByRole("button"));
    await waitFor(() => assertShown(screen.queryByText(t(id)), id));
    fireEvent.click(
      within(deleteDialog()).getByRole("button", {
        name: t("persistence.recovery.cancel"),
      }),
    );
    await waitFor(() => assertNotShown(deleteDialog(), "the confirmation"));
  };
  await says("task.persistence.read_failed");
  assertNotShown(
    within(notice()).queryByRole("button"),
    "a button on the first notice",
  );

  app.snapshot.capabilities.taskHistoryRecoveryAvailable = true;
  await app.publish();
  await says("task.persistence.read_failed_again");
  assertShown(
    within(notice()).queryByText(t("persistence.recovery.original_retained")),
    "that the file is kept",
  );
  await dialogSays("persistence.recovery.task.body_unread");

  app.snapshot.capabilities.taskHistoryPersistenceHealth = "corrupt";
  await app.publish();
  await says("task.persistence.corrupt");
  await dialogSays("persistence.recovery.task.body_unread");

  // A write that failed replaces nothing the list does not show.
  app.snapshot.capabilities.taskHistoryPersistenceHealth = "write_failed";
  await app.publish();
  await says("task.persistence.write_failed");
  await dialogSays("persistence.recovery.task.body");
});

test("while nobody can tell whether the last change was saved the notice says that messages wait, and offers to check again, not to replace", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      // As the Host writes it.
      Object.assign(
        snapshot.capabilities,
        JSON.parse(
          readFileSync(
            "frontend/src/contracts/__fixtures__/history-unconfirmed.fixture",
            "utf8",
          ),
        ),
      );
    },
  });
  const notice = document.querySelector(".task-persistence-error");
  assert.equal(
    notice?.querySelector("span")?.textContent,
    t("task.persistence.outcome_unknown"),
  );
  assertNotShown(
    within(notice).queryByText(t("persistence.recovery.original_retained")),
    "that a file is kept",
  );
  fireEvent.click(
    within(notice).getByRole("button", {
      name: t("persistence.recheck.action"),
    }),
  );
  await waitFor(() =>
    assertShown(
      screen.queryByText(t("persistence.recheck.body")),
      "what checking again does",
    ),
  );
  fireEvent.click(
    within(deleteDialog()).getByRole("button", {
      name: t("persistence.recheck.confirm"),
    }),
  );
  await waitFor(() =>
    assert.equal(app.named(command.recoverHistory).length, 1),
  );
  await app.answer(command.recoverHistory, { outcome: "outcome_unknown" });
  await waitFor(() =>
    assertShown(
      screen.queryByText(t("persistence.recheck.begun")),
      "that it is checked again",
    ),
  );

  // It was read back, and the change is not there. That is another notice: the
  // person asked for nothing of what it offers.
  app.snapshot.capabilities.taskHistoryPersistenceHealth = "write_failed";
  await app.publish();
  await waitFor(() =>
    assert.equal(
      document.querySelector(".task-persistence-error span")?.textContent,
      t("task.persistence.write_failed"),
    ),
  );
  await waitFor(() => assertNotShown(deleteDialog(), "any confirmation"));
  for (const id of [
    "persistence.recovery.task.title",
    "persistence.recovery.confirm",
    "persistence.recheck.begun",
  ])
    assertNotShown(screen.queryByText(t(id)), id);
  // What it offers is asked for on its own.
  fireEvent.click(
    within(document.querySelector(".task-persistence-error")).getByRole(
      "button",
      { name: t("persistence.recovery.action") },
    ),
  );
  await waitFor(() =>
    assertShown(
      screen.queryByText(t("persistence.recovery.task.title")),
      "the question whether to replace it",
    ),
  );
  assert.equal(app.named(command.recoverHistory).length, 1);
});

test("a confirmation to check again that is still open goes with what it was for", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.capabilities.taskHistoryPersistenceHealth = "outcome_unknown";
      snapshot.capabilities.taskHistoryRecoveryAvailable = true;
    },
  });
  fireEvent.click(
    within(document.querySelector(".task-persistence-error")).getByRole(
      "button",
      { name: t("persistence.recheck.action") },
    ),
  );
  await waitFor(() => assertShown(deleteDialog(), "the confirmation"));
  app.snapshot.capabilities.taskHistoryPersistenceHealth = "write_failed";
  await app.publish();
  await waitFor(() => assertNotShown(deleteDialog(), "any confirmation"));
  assert.equal(app.named(command.recoverHistory).length, 0);
});

// Archive's own generation checks (main's rules): an answer that arrives
// in a newer generation reads no view; a view read after a new generation
// began shows no notice.

test("an archive answered in a newer generation reads no view and shows nothing", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  // The Host archived it: the new generation's view lists it archived, so
  // the answer, were it taken, would offer its undo.
  app.snapshot.tasks.find((task) => task.id === "3").archived = true;
  await app.connect("2");
  await app.answer(command.archive, { taskId: "3", archived: true });
  // Any view it asked for is read at once.
  await act(async () => {
    for (const gate of app.refreshes) gate.resolve();
    await settled();
  });
  assert.equal(noticeText(), null);
  assert.equal(app.refreshes.length, 0);
});

test("an archive whose view is read after a new generation began shows no notice", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  app.snapshot.tasks.find((task) => task.id === "3").archived = true;
  await app.answer(command.archive, { taskId: "3", archived: true });
  await app.refreshed(1);
  // The new generation's view lists the Task archived.
  await app.connect("2");
  await app.viewRead(0);
  await act(settled);
  assert.equal(noticeText(), null);
});

test("an archive notice's undo waits while its Task is held", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  app.snapshot.tasks.find((task) => task.id === "3").archived = true;
  await app.answer(command.archive, { taskId: "3", archived: true });
  await app.refreshed(1);
  await app.publish();
  await app.viewRead(0);
  const undo = () => screen.getByRole("button", { name: t("archive.undo") });
  await waitFor(() => assert.equal(undo().disabled, false));
  fireEvent.click(undo());
  await waitFor(() => assert.equal(app.named(command.archive).length, 2));
  assert.deepEqual(app.named(command.archive)[1][1], {
    taskId: "3",
    archived: false,
  });
  await waitFor(() => assert.equal(undo().disabled, true));
  // Restored: the notice goes, and focus goes to the Task's entry.
  app.snapshot.tasks.find((task) => task.id === "3").archived = false;
  await app.answer(command.archive, { taskId: "3", archived: false });
  await app.refreshed(2);
  await app.publish();
  await app.viewRead(1);
  await waitFor(() => assert.equal(noticeText(), null));
  await waitFor(() =>
    assert.ok(
      document.activeElement === document.querySelector('[data-task-id="3"]'),
      "focus is on the restored Task's entry",
    ),
  );
});

test("a pin in flight shows nothing under its Task", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.pin"));
  await waitFor(() => assert.equal(app.named(command.setPinned).length, 1));
  const entry = document
    .querySelector('.task-list [data-task-recent="true"][data-task-id="3"]')
    .closest(".task-list-entry");
  assertNotShown(entry.querySelector("p[role=status]"), "a pin status");
});

// A compaction holds its Task too.

test("a compaction holds its Task until the view is read: its archive waits", async (ctx) => {
  const app = await renderApp(ctx, { setup: compactableTask });
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  await act(async () => {
    for (const gate of app.refreshes) gate.resolve();
  });
  const before = app.refreshes.length;
  const input = document.querySelector(".ai-composer textarea");
  fireEvent.change(input, { target: { value: "/compact" } });
  fireEvent.click(
    await screen.findByRole("option", { name: /Compact context/ }),
  );
  await waitFor(() => assert.equal(app.named(command.compact).length, 1));
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);
  await app.answer(command.compact, {
    accepted: true,
    taskId: "3",
    operationId: "9",
    reason: null,
  });
  await waitFor(() => assert.ok(app.refreshes.length > before));
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);
  await act(async () => {
    for (const gate of app.refreshes.slice(before)) gate.resolve();
  });
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
});

// What "timed-out mutations resync from Host state without automatic
// replay" read in App.tsx's source covered the commands still in the App
// too: a compaction whose answer is lost, and a model choice that fails,
// read the Host's view and are not sent again (main's rules).

/** Task 3 with a finished Run in its conversation, so it can be compacted. */
function compactableTask(snapshot) {
  const run = structuredClone(fixture.tasks[0].runs[0]);
  Object.assign(run, {
    phase: "completed",
    activity: null,
    terminal: {
      outcome: "completed",
      cause: null,
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      feedback: {
        guidance: "none",
        reason: null,
      },
      environmentFault: null,
      modelError: null,
      executionLoss: null,
    },
  });
  Object.assign(snapshot.tasks[0], { runs: [run], compactBlocker: null });
}

test("a compaction whose answer is lost holds its Task until the view is read, and is not sent again", async (ctx) => {
  const app = await renderApp(ctx, { setup: compactableTask });
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  await act(async () => {
    for (const gate of app.refreshes) gate.resolve();
  });
  const before = app.refreshes.length;
  const input = document.querySelector(".ai-composer textarea");
  fireEvent.change(input, { target: { value: "/compact" } });
  fireEvent.click(
    await screen.findByRole("option", { name: /Compact context/ }),
  );
  await waitFor(() => assert.equal(app.named(command.compact).length, 1));
  await app.fail(
    command.compact,
    new BridgeCommandTimeoutError(command.compact, 1),
  );
  await waitFor(() => assert.ok(app.refreshes.length > before));
  // The Host's view is read before the Task is free again.
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);
  await act(async () => {
    for (const gate of app.refreshes.slice(before)) gate.resolve();
  });
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  assert.equal(app.named(command.compact).length, 1);
});

test("a model choice that fails holds its Task until the view is read, and is not sent again", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      const provider = snapshot.models.providers[0];
      provider.models.push({
        ...provider.models[0],
        id: "second-model",
        displayName: "Second model",
      });
    },
  });
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  await act(async () => {
    for (const gate of app.refreshes) gate.resolve();
  });
  const before = app.refreshes.length;
  await app.user.click(screen.getByRole("combobox", { name: "Model" }));
  await app.user.click(
    await screen.findByRole("option", { name: "Second model", exact: true }),
  );
  await waitFor(() => assert.equal(app.named(command.selectModel).length, 1));
  await app.fail(
    command.selectModel,
    new BridgeCommandTimeoutError(command.selectModel, 1),
  );
  await waitFor(() => assert.ok(app.refreshes.length > before));
  // The Host's view is read before the Task is free again.
  await chooseFromMenu(app.user, "3", t("task.archive"));
  assert.equal(app.named(command.archive).length, 0);
  await act(async () => {
    for (const gate of app.refreshes.slice(before)) gate.resolve();
  });
  await chooseFromMenu(app.user, "3", t("task.archive"));
  await waitFor(() => assert.equal(app.named(command.archive).length, 1));
  assert.equal(app.named(command.selectModel).length, 1);
});

// A stop is the Run's own, one at a time for a Task; a new generation lets
// it be asked again. (It replaces a unit test of the PendingScopes class
// the stop latch was kept in; the latch is a Set now.)

test("a stop left unanswered by an older generation does not hold the Task's stop in a new one", async (ctx) => {
  const app = await renderApp(ctx, { running: true });
  const stop = () => screen.getByRole("button", { name: t("task.stop") });
  // Opening the Task scopes the next view to it.
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  await waitFor(() => assert.equal(stop().disabled, false));
  fireEvent.click(stop());
  await waitFor(() => assert.equal(app.named(command.stop).length, 1));
  await waitFor(() => assert.equal(stop().disabled, true));

  await app.connect("2");
  fireEvent.click(taskRows("3")[0]);
  await app.publish();
  await waitFor(() => assert.equal(stop().disabled, false));
  fireEvent.click(stop());
  await waitFor(() => assert.equal(app.named(command.stop).length, 2));
});

// Generation semantics: a Task list command's answer that arrives in a
// newer generation ends the command there and reads no committed view;
// main read one in the new generation. What the answer would show is gone
// already, on main too: the new generation closed the dialogs, and reset
// the feedback a late settle would write. So these hold the view read.

test("a rename answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx);
  await rename(app.user, "3", "Late name");
  await waitFor(() => assert.equal(app.named(command.rename).length, 1));
  await app.connect("2");
  await app.answer(command.rename, { taskId: "3", renamed: true });
  assert.equal(app.refreshes.length, 0);

  await rename(app.user, "5", "Late failure");
  await waitFor(() => assert.equal(app.named(command.rename).length, 2));
  await app.connect("3");
  await app.fail(command.rename, new Error("late failure"));
  assert.equal(app.refreshes.length, 0);
});

test("a deletion answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx);
  await confirmDeletion(app.user, "3");
  await waitFor(() => assert.equal(app.named(command.delete).length, 1));
  await app.connect("2");
  await app.fail(command.delete, new Error("late failure"));
  assert.equal(app.refreshes.length, 0);

  await confirmDeletion(app.user, "5");
  await waitFor(() => assert.equal(app.named(command.delete).length, 2));
  await app.connect("3");
  await app.answer(command.delete, { taskId: "5", deleting: true });
  assert.equal(app.refreshes.length, 0);
});

test("a pin answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx);
  await chooseFromMenu(app.user, "3", t("task.pin"));
  await waitFor(() => assert.equal(app.named(command.setPinned).length, 1));
  await app.connect("2");
  await app.answer(command.setPinned, {
    applied: false,
    taskId: "3",
    pinned: null,
    reason: "task_unavailable",
  });
  assert.equal(app.refreshes.length, 0);

  await chooseFromMenu(app.user, "3", t("task.pin"));
  await waitFor(() => assert.equal(app.named(command.setPinned).length, 2));
  await app.connect("3");
  await app.fail(command.setPinned, new Error("late failure"));
  assert.equal(app.refreshes.length, 0);
});

test("a project change answered in a newer generation reads no view", async (ctx) => {
  const app = await renderApp(ctx);
  const moveOut = async () => {
    await chooseFromMenu(app.user, "3", t("task.change_project"));
    const dialog = await screen.findByRole("dialog", {
      name: t("task.change_project"),
    });
    await app.user.click(
      within(dialog).getByRole("combobox", { name: t("task.project") }),
    );
    await app.user.click(
      await screen.findByRole("option", { name: t("task.no_project") }),
    );
  };
  await moveOut();
  await waitFor(() => assert.equal(app.named(command.setProject).length, 1));
  assert.deepEqual(app.named(command.setProject)[0][1], {
    taskId: "3",
    projectId: null,
  });
  await app.connect("2");
  await app.fail(command.setProject, new Error("late failure"));
  assert.equal(app.refreshes.length, 0);

  await moveOut();
  await waitFor(() => assert.equal(app.named(command.setProject).length, 2));
  await app.connect("3");
  await app.answer(command.setProject, {
    applied: true,
    taskId: "3",
    projectId: null,
    reason: null,
  });
  assert.equal(app.refreshes.length, 0);
});

test("a history recovery confirmed after the session became unavailable is not sent", async (ctx) => {
  const app = await renderApp(ctx, {
    setup(snapshot) {
      snapshot.capabilities.taskHistoryPersistenceHealth = "read_failed";
      snapshot.capabilities.taskHistoryRecoveryAvailable = true;
    },
  });
  fireEvent.click(
    within(document.querySelector(".task-persistence-error")).getByRole(
      "button",
      { name: t("persistence.recovery.action") },
    ),
  );
  const dialog = await waitFor(() => {
    const found = deleteDialog();
    assertShown(found, "the recovery confirmation");
    return found;
  });
  await app.raise("onViewSyncFailed", true);
  fireEvent.click(
    within(dialog).getByRole("button", {
      name: t("persistence.recovery.confirm"),
    }),
  );
  // The notice says the recovery failed, as for any call that did not end.
  await waitFor(() =>
    assert.equal(
      document.querySelector(".task-persistence-error small[role=status]")
        ?.textContent,
      t("persistence.recovery.failed"),
    ),
  );
  assert.equal(app.named(command.recoverHistory).length, 0);
});

// The history recovery's notice, without the App: in it, a new generation
// drops the snapshot and the notice with it, so an older answer has
// nowhere to show. Here the notice stays mounted across the generation.

test("without a remount, a history recovery answered in a newer generation shows nothing and ends its wait", async (ctx) => {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const sent = [];
  const answer = deferred();
  ctx.mock.method(BridgeClient.prototype, "bridge", () => ({
    invoke(name, payload) {
      sent.push([name, payload]);
      return answer.promise;
    },
    on: () => () => {},
  }));
  const generationNow = { current: "1" };
  function Recovery() {
    const taskList = useTaskList({
      snapshot: { ...fixture, taskIndex: [] },
      snapshotLoaded: true,
      feedback: feedbackWriter,
      generationNow,
      openTask() {},
    });
    return createElement(
      TaskListProvider,
      { value: taskList },
      createElement(TaskHistoryRecovery, {
        capabilities: {
          taskHistoryPersistenceHealth: "read_failed",
          taskHistoryRecoveryAvailable: true,
        },
        revision: "9",
      }),
    );
  }
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement(
        HostProvider,
        { client: new BridgeClient() },
        createElement(Recovery),
      ),
    ),
  );
  await waitFor(() => assert.equal(connections.length, 1));
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);

  fireEvent.click(
    screen.getByRole("button", { name: t("persistence.recovery.action") }),
  );
  const confirm = await waitFor(() =>
    within(deleteDialog()).getByRole("button", {
      name: t("persistence.recovery.confirm"),
    }),
  );
  fireEvent.click(confirm);
  await waitFor(() => assert.equal(sent.length, 1));
  assert.deepEqual(sent[0], [
    command.recoverHistory,
    { expectedRevision: "9" },
  ]);
  generationNow.current = "2";
  await raise("onGeneration", "2");
  await raise("onSecurityInvalidated", "1", "2");
  await raise("onReady", true);
  await act(async () => {
    answer.resolve({ outcome: "stale_revision" });
    await settled();
  });
  // Nothing to show, and the wait is over: the confirmation can be used.
  assertNotShown(
    document.querySelector(".task-persistence-error small[role=status]"),
    "an answer",
  );
  await waitFor(() =>
    assert.equal(
      within(deleteDialog()).getByRole("button", {
        name: t("persistence.recovery.confirm"),
      }).disabled,
      false,
    ),
  );
});

// A Task's pin and project change begin their feedback before the command
// is asked for. A handler of a render from before the session became
// unavailable still asks; nothing is sent, and what began must end.

test("a pin or project change the session cannot take leaves no feedback pending", async (ctx) => {
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const sent = [];
  ctx.mock.method(BridgeClient.prototype, "bridge", () => ({
    invoke(name, payload) {
      sent.push([name, payload]);
      return new Promise(() => {});
    },
    on: () => () => {},
  }));
  feedbackWriter.clear();
  const rendered = [];
  function Pins() {
    rendered.push(
      useTaskList({
        snapshot: { ...fixture, taskIndex: [] },
        snapshotLoaded: true,
        feedback: feedbackWriter,
        generationNow: { current: "1" },
        openTask() {},
      }),
    );
    return null;
  }
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement(
        HostProvider,
        { client: new BridgeClient() },
        createElement(Pins),
      ),
    ),
  );
  await waitFor(() => assert.equal(connections.length, 1));
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  // The render the person acted on still had the session available.
  const asked = rendered.at(-1);
  await raise("onViewSyncFailed", true);
  const task = {
    id: "3",
    archived: false,
    historyReadOnly: false,
    lifecycle: "open",
    deletionStatus: "idle",
  };
  await act(() => asked.setPinned(task, true));
  await act(() => asked.setProject(task, null));
  assert.deepEqual(sent, []);
  const entries = feedbackStore.get().entries;
  assert.equal(entries["task:pin:3"], undefined, "the pin's feedback ended");
  assert.equal(
    entries["task:project:3"],
    undefined,
    "the project change's feedback ended",
  );
});
