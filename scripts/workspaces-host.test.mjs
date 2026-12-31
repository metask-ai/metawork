import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The workspace commands as the whole App runs them (features/workspaces):
// choosing a directory for a new task's draft, Add project, and a project's
// pin, folder and removal. The AppConnection never talks to a Host: the test
// raises its callbacks, so a snapshot, a new generation and each wait for a
// committed view happen where the test says. The `metawork.workspaces`
// commands are answered at the client's native bridge, by command name, the
// same however the client sends them.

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
const { ProjectHeading } = await vite.ssrLoadModule(
  "/src/features/workspaces/ProjectHeading.tsx",
);
const { TaskWorkspaceDirectory } = await vite.ssrLoadModule(
  "/src/features/workspaces/TaskWorkspaceDirectory.tsx",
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
  choose: "metawork.workspaces.choose",
  addProject: "metawork.workspaces.addProject",
  open: "metawork.workspaces.open",
  removeProject: "metawork.workspaces.removeProject",
  setProjectPinned: "metawork.workspaces.setProjectPinned",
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

/**
 * The whole App over an AppConnection the test drives, in generation "1",
 * with the fixture's project "metawork-test" and a second model to choose.
 * `refreshes` holds each wait for a committed view, which the test ends;
 * `sent` records the workspace commands the bridge was given, answered by
 * `replies` (by default never). `setup` changes the Host's snapshot first.
 */
async function renderApp(ctx, { replies = {}, setup = () => {} } = {}) {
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
  const bridge = {
    invoke(name, payload) {
      if (!name.startsWith("metawork.workspaces."))
        return Promise.reject(new Error("Native Host bridge is unavailable"));
      sent.push([name, payload]);
      const reply = replies[name];
      return reply ? reply(payload) : new Promise(() => {});
    },
    on: () => () => {},
  };
  ctx.mock.method(BridgeClient.prototype, "bridge", () => bridge);

  const snapshot = structuredClone(fixture);
  // A draft without a directory can be sent into an automatic one.
  snapshot.capabilities.automaticWorkspaces = true;
  const provider = snapshot.models.providers[0];
  provider.models.push({
    ...provider.models[0],
    id: "second-model",
    displayName: "Second model",
  });
  const workspace = snapshot.workspaces[0];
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
  await waitFor(() => assert.ok(projectHeading()));
  return {
    user: userEvent.setup({ document }),
    snapshot,
    workspace,
    sent,
    refreshes,
    raise,
    publish,
    connect,
    /** Waits until `count` waits for a committed view were asked for. */
    refreshed: (count) => waitFor(() => assert.equal(refreshes.length, count)),
    /** The commands of one name the bridge was given. */
    named: (name) => sent.filter(([sentName]) => sentName === name),
  };
}

function projectHeading() {
  return screen.getByRole("button", { name: "metawork-test", exact: true });
}

const projects = () =>
  within(screen.getByRole("region", { name: t("task.projects") }));
const directorySelector = () =>
  screen.getByRole("combobox", { name: "Choose working directory" });
const modelSelector = () => screen.getByRole("combobox", { name: "Model" });
const send = () => screen.getByRole("button", { name: "Send", exact: true });

/** Opens a new task's draft and writes in it, so it could be sent. */
async function draftNewTask(user) {
  await user.click(
    screen.getByRole("button", { name: "New task", exact: true }),
  );
  const textarea = await waitFor(() => {
    const found = document.querySelector(".ai-composer textarea");
    assert.ok(found, "the Composer is shown");
    return found;
  });
  await user.type(textarea, "Work in a directory");
  await waitFor(() => assert.equal(send().disabled, false));
}

async function chooseLocalFolder(user) {
  await user.click(directorySelector());
  await user.click(
    await screen.findByRole("option", { name: "Open local folder" }),
  );
}

/** Asks for the second model; the draft takes it only when it may change. */
async function chooseSecondModel(user) {
  await user.click(modelSelector());
  await user.click(
    await screen.findByRole("option", { name: "Second model", exact: true }),
  );
}

const workspaceNotice = () =>
  document.querySelector(".composer-workspace-notice > p")?.textContent ?? null;

async function openProjectMenuItem(user, name) {
  fireEvent.contextMenu(projectHeading());
  await user.click(await screen.findByRole("menuitem", { name, exact: true }));
}

// workspace.choose: a directory choice and Add project hold
// it, and while either is in flight the new task's draft can be neither
// sent nor moved to another directory or model.

test("a directory choice holds the draft until the view it made is read, then gives it the directory", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [command.choose]: () => reply.promise },
  });
  await draftNewTask(app.user);
  const before = directorySelector().textContent;
  await chooseLocalFolder(app.user);
  assert.equal(app.named(command.choose).length, 1);
  await waitFor(() => assert.equal(send().disabled, true));
  assert.equal(directorySelector().disabled, true);
  await chooseSecondModel(app.user);
  assert.equal(modelSelector().textContent, "Fixture model");

  await act(async () =>
    reply.resolve({ selected: true, workspaceId: app.workspace.id }),
  );
  await app.refreshed(1);
  // The view is read before the draft takes the directory, and the draft
  // stays held while it is.
  assert.equal(directorySelector().textContent, before);
  assert.equal(send().disabled, true);
  await act(async () => app.refreshes[0].resolve());
  await waitFor(() =>
    assert.equal(directorySelector().textContent, "metawork-test"),
  );
  assert.equal(send().disabled, false);
  assert.equal(directorySelector().disabled, false);
  assert.equal(workspaceNotice(), null);
  await chooseSecondModel(app.user);
  await waitFor(() =>
    assert.equal(modelSelector().textContent, "Second model"),
  );
  assert.equal(app.named(command.choose).length, 1);
});

test("a directory choice the Host made is applied even when its view cannot be read", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.choose]: async () => ({
        selected: true,
        workspaceId: app.workspace.id,
      }),
    },
  });
  await draftNewTask(app.user);
  await chooseLocalFolder(app.user);
  await app.refreshed(1);
  await act(async () => app.refreshes[0].reject(new Error("ViewUnreadable")));
  await waitFor(() =>
    assert.equal(directorySelector().textContent, "metawork-test"),
  );
  // The read that failed is the connection's to report.
  assert.equal(workspaceNotice(), null);
  assert.equal(send().disabled, false);
  assert.equal(app.refreshes.length, 1);
});

test("a directory chosen for the first time takes no message until a view shows it", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.choose]: async () => ({ selected: true, workspaceId: "2" }),
    },
  });
  await draftNewTask(app.user);
  await chooseLocalFolder(app.user);
  await app.refreshed(1);
  await act(async () => app.refreshes[0].reject(new Error("ViewUnreadable")));
  await waitFor(() => assert.equal(directorySelector().disabled, false));
  assert.equal(send().disabled, true);
  assert.equal(workspaceNotice(), null);
  app.snapshot.workspaces.push({
    ...structuredClone(app.workspace),
    id: "2",
    displayName: "Chosen directory",
    canonicalRoot: "/chosen",
    projectEntry: false,
  });
  await app.publish();
  assert.equal(directorySelector().textContent, "Chosen directory");
  assert.equal(send().disabled, false);
});

test("a directory choice the Host refuses explains itself without waiting for a view", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.choose]: async () => {
        throw new Error("WorkspaceDirectoryCapacity");
      },
    },
  });
  await draftNewTask(app.user);
  await chooseLocalFolder(app.user);
  await waitFor(() =>
    assert.equal(workspaceNotice(), t("workspace.directory_capacity")),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(send().disabled, false);
});

test("Add project holds the draft until its view is read, and shows its failure before that", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [command.addProject]: () => reply.promise },
  });
  await draftNewTask(app.user);
  const addProject = projects().getByRole("button", { name: "Add project" });
  await app.user.click(addProject);
  assert.equal(app.named(command.addProject).length, 1);
  await waitFor(() => assert.equal(send().disabled, true));
  assert.equal(directorySelector().disabled, true);
  await chooseSecondModel(app.user);
  assert.equal(modelSelector().textContent, "Fixture model");
  // One at a time: a second Add project sends nothing.
  await app.user.click(addProject);
  assert.equal(app.named(command.addProject).length, 1);

  await act(async () => reply.reject(new Error("WorkspaceDirectoryCapacity")));
  await app.refreshed(1);
  // The failure shows while the view is still awaited, and the draft stays
  // held until it is read.
  await projects().findByText(t("workspace.directory_capacity"));
  assert.equal(send().disabled, true);
  await act(async () => app.refreshes[0].resolve());
  await waitFor(() => assert.equal(send().disabled, false));
  assert.equal(directorySelector().disabled, false);
  assert.equal(app.named(command.choose).length, 0);
});

test("Add project that succeeds shows nothing, even when its view cannot be read", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.addProject]: async () => ({
        selected: true,
        workspaceId: app.workspace.id,
      }),
    },
  });
  await draftNewTask(app.user);
  await app.user.click(projects().getByRole("button", { name: "Add project" }));
  await app.refreshed(1);
  assert.equal(feedbackStore.get().entries["workspace:add-project"], undefined);
  await act(async () => app.refreshes[0].reject(new Error("ViewUnreadable")));
  await waitFor(() => assert.equal(send().disabled, false));
  assert.equal(
    projects().queryByText(t("task.add_project_failed")) === null,
    true,
  );
  assert.equal(feedbackStore.get().entries["workspace:add-project"], undefined);
});

test("a directory choice waits while Add project is in flight", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: { [command.addProject]: () => new Promise(() => {}) },
  });
  await draftNewTask(app.user);
  await app.user.click(projects().getByRole("button", { name: "Add project" }));
  await waitFor(() => assert.equal(directorySelector().disabled, true));
  assert.equal(app.named(command.choose).length, 0);
});

// Add project is unavailable while it would do nothing: a directory
// choice, the draft's or its own, holds `workspace.choose`.
const addProjectButton = () =>
  projects().getByRole("button", { name: t("task.add_project") });

test("Add project is unavailable while the draft's directory choice is in flight, until the view it made is read", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [command.choose]: () => reply.promise },
  });
  await draftNewTask(app.user);
  assert.equal(addProjectButton().disabled, false);
  await chooseLocalFolder(app.user);
  await waitFor(() => assert.equal(addProjectButton().disabled, true));
  await act(async () =>
    reply.resolve({ selected: true, workspaceId: app.workspace.id }),
  );
  await app.refreshed(1);
  // Held through the view the choice made, as the draft is.
  assert.equal(addProjectButton().disabled, true);
  await act(async () => app.refreshes[0].resolve());
  await waitFor(() => assert.equal(addProjectButton().disabled, false));
  assert.equal(app.named(command.addProject).length, 0);
});

test("Add project in flight makes its own button unavailable; a new generation frees it at once", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: { [command.addProject]: () => new Promise(() => {}) },
  });
  await app.user.click(addProjectButton());
  assert.equal(app.named(command.addProject).length, 1);
  await waitFor(() => assert.equal(addProjectButton().disabled, true));
  // The older generation's choice never answers; the button is free now.
  await app.connect("2");
  await waitFor(() => assert.equal(addProjectButton().disabled, false));
});

test("a Task history persistence failure holds neither the draft's directory nor its sending; the session does", async (ctx) => {
  const app = await renderApp(ctx, {
    setup: (snapshot) => {
      snapshot.capabilities.taskHistoryPersistenceHealth = "write_failed";
    },
  });
  await draftNewTask(app.user);
  assert.ok(document.querySelector(".task-persistence-error"));
  assert.equal(directorySelector().disabled, false);
  assert.equal(send().disabled, false);
  await app.raise("onReady", false);
  await waitFor(() => assert.equal(directorySelector().disabled, true));
  assert.equal(send().disabled, true);
});

async function openSettings(user) {
  await user.click(
    screen.getByRole("button", { name: /Account and application menu/ }),
  );
  await user.click(await screen.findByRole("menuitem", { name: "Settings" }));
  await waitFor(() => assert.ok(document.querySelector(".settings-page")));
}

async function closeSettings(user) {
  await user.click(screen.getByRole("button", { name: "Back to main view" }));
  await waitFor(() =>
    assert.equal(document.querySelector(".settings-page") === null, true),
  );
}

for (const outcome of ["chosen", "failed"])
  test(`a choice answered after its draft left view is neither applied nor explained when the draft returns; ${outcome}`, async (ctx) => {
    const reply = deferred();
    const app = await renderApp(ctx, {
      replies: { [command.choose]: () => reply.promise },
    });
    await draftNewTask(app.user);
    const before = directorySelector().textContent;
    await chooseLocalFolder(app.user);
    await openSettings(app.user);
    if (outcome === "chosen") {
      await act(async () =>
        reply.resolve({ selected: true, workspaceId: app.workspace.id }),
      );
      await app.refreshed(1);
      await act(async () => app.refreshes[0].resolve());
    } else await act(async () => reply.reject(new Error("DialogFailed")));
    await closeSettings(app.user);
    await waitFor(() => assert.equal(send().disabled, false));
    assert.equal(directorySelector().textContent, before);
    assert.equal(workspaceNotice(), null);
  });

// A project's pin, folder and removal.

const pinNotice = () =>
  document
    .querySelector('.task-project[data-workspace-id="1"]')
    ?.parentElement?.querySelector(".task-list-empty[role=status]")
    ?.textContent ?? null;

/** What the pin's failure says in its details, opened by the person. */
async function pinDetails(user) {
  await user.click(await projects().findByText(t("feedback.details")));
  return projects().getByText(t("feedback.details")).parentElement;
}

test("a pin the Host rejects explains itself before the view is read", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.setProjectPinned]: async ({ workspaceId }) => ({
        accepted: false,
        workspaceId,
        reason: "workspace_changed",
      }),
    },
  });
  await openProjectMenuItem(app.user, "Pin project");
  assert.deepEqual(app.named(command.setProjectPinned)[0][1], {
    workspaceId: app.workspace.id,
    expectedWorkspaceEpoch: app.workspace.epoch,
    pinned: true,
  });
  await app.refreshed(1);
  await screen.findByText(t("workspace.pin_failed"));
  const details = await pinDetails(app.user);
  await waitFor(() =>
    assert.ok(details.textContent.includes("workspace_changed")),
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(app.refreshes.length, 1);
});

test("an applied pin shows nothing and still reads the view, even when that fails", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.setProjectPinned]: async ({ workspaceId }) => ({
        accepted: true,
        workspaceId,
        reason: null,
      }),
    },
  });
  await openProjectMenuItem(app.user, "Pin project");
  await app.refreshed(1);
  assert.equal(feedbackStore.get().entries["workspace:pin:1"], undefined);
  await act(async () => app.refreshes[0].reject(new Error("ViewUnreadable")));
  assert.equal(feedbackStore.get().entries["workspace:pin:1"], undefined);
  assert.equal(screen.queryByText(t("workspace.pin_failed")) === null, true);
});

for (const confirmed of [true, false])
  test(`a pin that times out reads the view before it explains itself; confirmed=${confirmed}`, async (ctx) => {
    const app = await renderApp(ctx, {
      replies: {
        [command.setProjectPinned]: async () => {
          throw new BridgeCommandTimeoutError(command.setProjectPinned, 10000);
        },
      },
    });
    await openProjectMenuItem(app.user, "Pin project");
    await app.refreshed(1);
    assert.equal(
      feedbackStore.get().entries["workspace:pin:1"]?.id,
      "feedback.pending",
    );
    if (confirmed) {
      app.workspace.projectPinned = true;
      await app.publish();
    }
    await act(async () => app.refreshes[0].resolve());
    if (confirmed) {
      await waitFor(() =>
        assert.equal(feedbackStore.get().entries["workspace:pin:1"], undefined),
      );
      assert.equal(
        screen.queryByText(t("workspace.pin_not_confirmed")) === null,
        true,
      );
    } else {
      await screen.findByText(t("workspace.pin_not_confirmed"));
      const { diagnostic } = feedbackStore.get().entries["workspace:pin:1"];
      const details = await pinDetails(app.user);
      await waitFor(() => assert.ok(details.textContent.includes(diagnostic)));
    }
    assert.equal(app.named(command.setProjectPinned).length, 1);
  });

test("no pin is sent while the session is unavailable", async (ctx) => {
  const app = await renderApp(ctx);
  await app.raise("onReady", false);
  await openProjectMenuItem(app.user, "Pin project");
  assert.equal(app.named(command.setProjectPinned).length, 0);
  assert.equal(feedbackStore.get().entries["workspace:pin:1"], undefined);
});

test("a project's folder, new task and removal wait for the session", async (ctx) => {
  const app = await renderApp(ctx);
  await app.raise("onReady", false);
  assert.equal(
    screen.getByRole("button", {
      name: "New conversation in “metawork-test”",
    }).disabled,
    true,
  );
  fireEvent.contextMenu(projectHeading());
  const open = await screen.findByRole("menuitem", {
    name: "Open project folder",
  });
  assert.equal(open.getAttribute("aria-disabled"), "true");
  await app.user.click(
    await screen.findByRole("menuitem", {
      name: "Remove project",
      exact: true,
    }),
  );
  const dialog = await screen.findByRole("alertdialog");
  assert.equal(
    within(dialog).getByRole("button", { name: "Remove project", exact: true })
      .disabled,
    true,
  );
  assert.equal(app.sent.length, 0);
});

test("opening a project folder reads no view and explains a failure", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.open]: async () => ({
        opened: false,
        reason: "directory_unavailable",
      }),
    },
  });
  await app.user.click(
    screen.getByRole("button", { name: "Project actions for metawork-test" }),
  );
  await app.user.click(
    await screen.findByRole("menuitem", { name: "Open project folder" }),
  );
  await screen.findByText(t("workspace.open_failed.directory_unavailable"));
  assert.deepEqual(app.named(command.open)[0][1], {
    workspaceId: app.workspace.id,
    expectedWorkspaceEpoch: app.workspace.epoch,
  });
  assert.equal(app.refreshes.length, 0);
});

async function confirmRemoval(user) {
  await openProjectMenuItem(user, "Remove project");
  const dialog = await screen.findByRole("alertdialog");
  const remove = within(dialog).getByRole("button", {
    name: "Remove project",
    exact: true,
  });
  await user.click(remove);
  return { dialog, remove };
}

test("a removal reads the view before its confirmation closes", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.removeProject]: async ({ workspaceId }) => ({
        workspaceId,
        accepted: true,
        reason: null,
      }),
    },
  });
  const { remove } = await confirmRemoval(app.user);
  assert.deepEqual(app.named(command.removeProject)[0][1], {
    workspaceId: app.workspace.id,
    expectedWorkspaceEpoch: app.workspace.epoch,
  });
  await app.refreshed(1);
  assert.ok(screen.queryByRole("alertdialog"), "the confirmation stays");
  assert.equal(remove.disabled, true);
  app.workspace.projectEntry = false;
  await app.publish();
  await act(async () => app.refreshes[0].resolve());
  await waitFor(() =>
    assertNotShown(screen.queryByRole("alertdialog"), "The confirmation"),
  );
  assert.equal(app.named(command.removeProject).length, 1);
});

test("a removal the Host made closes its confirmation even when its view cannot be read", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.removeProject]: async ({ workspaceId }) => ({
        workspaceId,
        accepted: true,
        reason: null,
      }),
    },
  });
  await confirmRemoval(app.user);
  await app.refreshed(1);
  await act(async () => app.refreshes[0].reject(new Error("ViewUnreadable")));
  await waitFor(() =>
    assertNotShown(screen.queryByRole("alertdialog"), "The confirmation"),
  );
});

test("a removal the Host refuses says so in its confirmation, whether or not its view can be read", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [command.removeProject]: async ({ workspaceId }) => ({
        workspaceId,
        accepted: false,
        reason: "workspace_changed",
      }),
    },
  });
  const { dialog, remove } = await confirmRemoval(app.user);
  await app.refreshed(1);
  await act(async () => app.refreshes[0].reject(new Error("ViewUnreadable")));
  const alert = await within(dialog).findByRole("alert");
  assert.equal(alert.textContent, t("workspace.remove_failed"));
  assert.equal(remove.disabled, false);
});

// What an older generation held ends with it, and an answer
// it brings back is not shown, applied or followed by a read of the view.

test("a new generation ends a directory choice's hold; its answer is neither applied nor followed by a view", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [command.choose]: () => reply.promise },
  });
  await draftNewTask(app.user);
  const before = directorySelector().textContent;
  await chooseLocalFolder(app.user);
  await waitFor(() => assert.equal(send().disabled, true));
  await app.connect("2");
  // The new generation starts with nothing of the old one held.
  await waitFor(() => assert.equal(send().disabled, false));
  assert.equal(directorySelector().disabled, false);
  await act(async () =>
    reply.resolve({ selected: true, workspaceId: app.workspace.id }),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(directorySelector().textContent, before);
  assert.equal(workspaceNotice(), null);
  assert.equal(send().disabled, false);
});

test("a new generation ends Add project's hold; its failure shows nothing and no view is read", async (ctx) => {
  const replies = [];
  const app = await renderApp(ctx, {
    replies: {
      [command.addProject]: () => {
        const reply = deferred();
        replies.push(reply);
        return reply.promise;
      },
    },
  });
  await draftNewTask(app.user);
  await app.user.click(projects().getByRole("button", { name: "Add project" }));
  await waitFor(() => assert.equal(send().disabled, true));
  await app.connect("2");
  await waitFor(() => assert.equal(send().disabled, false));
  // Add project can be asked again in the new generation.
  await app.user.click(projects().getByRole("button", { name: "Add project" }));
  assert.equal(app.named(command.addProject).length, 2);
  await act(async () =>
    replies[0].reject(new Error("WorkspaceDirectoryCapacity")),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(
    projects().queryByText(t("workspace.directory_capacity")) === null,
    true,
  );
  // The new one still holds the draft.
  assert.equal(send().disabled, true);
});

test("a pin answered in a newer generation shows nothing and reads no view", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [command.setProjectPinned]: () => reply.promise },
  });
  await openProjectMenuItem(app.user, "Pin project");
  assert.equal(app.named(command.setProjectPinned).length, 1);
  await app.connect("2");
  await act(async () =>
    reply.resolve({
      accepted: false,
      workspaceId: app.workspace.id,
      reason: "workspace_changed",
    }),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(feedbackStore.get().entries["workspace:pin:1"], undefined);
  assert.equal(screen.queryByText(t("workspace.pin_failed")) === null, true);
});

test("a removal answered in a newer generation reads no view", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [command.removeProject]: () => reply.promise },
  });
  await confirmRemoval(app.user);
  assert.equal(app.named(command.removeProject).length, 1);
  await app.connect("2");
  await act(async () =>
    reply.resolve({
      workspaceId: app.workspace.id,
      accepted: true,
      reason: null,
    }),
  );
  assert.equal(app.refreshes.length, 0);
  assertNotShown(screen.queryByRole("alert"), "A removal failure");
});

/**
 * One element under a HostProvider whose client offers `workspaces` and
 * whose AppConnection the test drives, ready in generation "1": nothing
 * above it remounts on a new generation, as the Task list does.
 */
async function renderUnderHost(ctx, element, workspaces) {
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
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement(HostProvider, { client: { workspaces } }, element),
    ),
  );
  await waitFor(() => assert.equal(connections.length, 1));
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  const connect = async (generation) => {
    await raise("onGeneration", generation);
    await raise("onSecurityInvalidated", "1", generation);
    await raise("onReady", true);
  };
  await connect("1");
  return { refreshes, connect, raise };
}

test("without the Task list's generation key, a removal answered in a newer generation shows no failure and frees its confirmation", async (ctx) => {
  const reply = deferred();
  const workspace = structuredClone(fixture.workspaces[0]);
  const host = await renderUnderHost(
    ctx,
    createElement(
      ProjectHeading,
      { workspace, onNewTask() {} },
      createElement("button", { type: "button" }, workspace.displayName),
    ),
    { removeProject: () => reply.promise },
  );
  const user = userEvent.setup({ document });
  const { dialog, remove } = await confirmRemoval(user);
  assert.equal(remove.disabled, true);
  await host.connect("2");
  await act(async () =>
    reply.resolve({ workspaceId: workspace.id, accepted: true, reason: null }),
  );
  await waitFor(() => assert.equal(remove.disabled, false));
  assertNotShown(within(dialog).queryByRole("alert"), "A removal failure");
  assert.equal(host.refreshes.length, 0);
});

test("without a remount, a folder opened from Task information and answered in a newer generation shows no failure", async (ctx) => {
  const reply = deferred();
  const workspace = structuredClone(fixture.workspaces[0]);
  const host = await renderUnderHost(
    ctx,
    createElement(
      "dl",
      null,
      createElement(TaskWorkspaceDirectory, { workspace }),
    ),
    { open: () => reply.promise },
  );
  const user = userEvent.setup({ document });
  const open = screen.getByRole("button", { name: "Open project folder" });
  await user.click(open);
  assert.equal(open.disabled, true);
  await host.connect("2");
  await act(async () => reply.reject(new Error("the old connection ended")));
  await waitFor(() => assert.equal(open.disabled, false));
  assertNotShown(screen.queryByRole("alert"), "An open failure");
  assert.equal(host.refreshes.length, 0);
});

test("Task information's folder waits for the session", async (ctx) => {
  const workspace = structuredClone(fixture.workspaces[0]);
  const host = await renderUnderHost(
    ctx,
    createElement(
      "dl",
      null,
      createElement(TaskWorkspaceDirectory, { workspace }),
    ),
    { open: async () => ({ opened: true }) },
  );
  const open = screen.getByRole("button", { name: "Open project folder" });
  assert.equal(open.disabled, false);
  await host.raise("onReady", false);
  assert.equal(open.disabled, true);
});
