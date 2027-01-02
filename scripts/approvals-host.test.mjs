import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The approval commands as the whole App runs them: a Task's approval mode
// change and the answer to a permission request (features/approvals). The
// AppConnection never talks to a Host: the test raises its callbacks, so a
// snapshot, a new generation and each wait for a committed view happen
// where the test says. The two Host commands are answered at the client's
// transport, by command name.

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

const { act, cleanup, fireEvent, render, screen, waitFor } =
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
const { AttachmentRequests } = await vite.ssrLoadModule(
  "/src/services/requests/attachments.ts",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { feedbackStore } = await vite.ssrLoadModule("/src/stores/feedback.ts");
const { snapshotStore } = await vite.ssrLoadModule("/src/stores/snapshot.ts");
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
const setModeCommand = "metawork.tasks.setApprovalMode";
const respondCommand = "metawork.tasks.respondUi";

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

/** A permission request of the Task's current Run, waiting for a person. */
function permissionRequest(requestId = "11") {
  return {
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
  };
}

/**
 * The whole App over an AppConnection the test drives. The session connects
 * in generation "1" with one Task, "Approval task", opened. `refreshes`
 * holds each wait for a committed view, which the test ends; `sent` records
 * the approval commands the transport was given, answered by `replies`.
 */
async function renderApp(ctx, { task = {}, replies = {}, client = {} } = {}) {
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
    ...client,
  }))
    if (name.startsWith("attachments."))
      ctx.mock.method(
        AttachmentRequests.prototype,
        name.slice("attachments.".length),
        fn,
      );
    else ctx.mock.method(BridgeClient.prototype, name, fn);
  const sent = [];
  const invoke = BridgeClient.prototype.invoke;
  ctx.mock.method(
    BridgeClient.prototype,
    "invoke",
    function (command, payload, ...rest) {
      if (command === setModeCommand || command === respondCommand) {
        sent.push([command, payload]);
        const reply = replies[command];
        return reply ? reply(payload) : new Promise(() => {});
      }
      return invoke.call(this, command, payload, ...rest);
    },
  );

  const snapshot = structuredClone(fixture);
  const source = snapshot.tasks[0];
  Object.assign(source, {
    title: "Approval task",
    availableApprovalModes: ["manual", "auto_review", "full_access"],
    ...task,
  });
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
  /** Opens the Task from the list, and the Host shows it. */
  const openTask = async () => {
    const entry = await waitFor(() => {
      const found = document.querySelector('[data-task-id="3"]');
      assert.ok(found, "the Task is listed");
      return found;
    });
    await act(async () =>
      fireEvent.click(entry.querySelector("button") ?? entry),
    );
    await publish();
    await waitFor(() =>
      assert.ok(document.getElementById("task-approval-mode-3")),
    );
  };
  await connect("1");
  await openTask();
  return {
    openTask,
    snapshot,
    source,
    sent,
    refreshes,
    raise,
    publish,
    connect,
    /**
     * The Host's next revision delivered inside the caller's act scope: it is
     * accepted at once and rendered only when that scope ends.
     */
    accept: () => {
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      connection().callbacks.onSnapshot(view(), generation);
    },
    /** Waits until `count` waits for a committed view were asked for. */
    refreshed: (count) => waitFor(() => assert.equal(refreshes.length, count)),
  };
}

/**
 * The open Task's approval mode menu. A new task's draft has a menu of its
 * own with the same name: this is the one with the Task's id, and its
 * absence fails.
 */
const modeTrigger = () => {
  const trigger = document.getElementById("task-approval-mode-3");
  assert.ok(trigger, "the Task's approval mode menu is shown");
  return trigger;
};

async function chooseMode(label) {
  const user = userEvent.setup({ document });
  await user.click(modeTrigger());
  await user.click(await screen.findByRole("option", { name: label }));
}

const modeStatus = () =>
  document.querySelector(".task-approval-feedback")?.textContent ?? null;

test("a mode change is sent once with the Task's CAS tokens and shows as pending", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: () => reply.promise },
  });
  await chooseMode(/Full access/);
  assert.deepEqual(app.sent, [
    [
      setModeCommand,
      {
        taskId: "3",
        targetMode: "full_access",
        expectedBindingEpoch: app.source.binding.epoch,
        expectedApprovalRevision: "1",
      },
    ],
  ]);
  assert.equal(modeTrigger().disabled, true);
  assert.equal(modeStatus(), t("permission.change.pending"));
  assert.equal(
    feedbackStore.get().entries["permission:3"]?.id,
    "feedback.pending",
  );
  assert.equal(app.refreshes.length, 0);
});

const notices = () =>
  [...document.querySelectorAll(".feedback-notice")]
    .map((notice) => notice.textContent)
    .join("\n");

const accepted = (approvalRevision = "2") => ({
  accepted: true,
  taskId: "3",
  approvalRevision,
  reason: null,
});

test("an accepted change updates its request before it waits for the committed view", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: async () => accepted() },
  });
  await chooseMode(/Full access/);
  await app.refreshed(1);
  // The view the command waits for already holds the Host's failure: only a
  // request already waiting for its snapshot takes it as its own.
  app.source.approvalResult = {
    revision: "2",
    outcome: "failed",
    reason: "budget_required",
  };
  await app.publish();
  assert.equal(modeStatus(), t("permission.change.failure.budget_required"));
  assert.equal(modeTrigger().disabled, false);
  // The menu shows the Host's failure; the title bar repeats nothing.
  assert.equal(feedbackStore.get().entries["permission:3"], undefined);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(app.refreshes.length, 1);
});

test("a rejected change shows the Host's reason, frees the menu and waits for the committed view", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [setModeCommand]: async () => ({
        accepted: false,
        taskId: "3",
        approvalRevision: null,
        reason: "stale_revision",
      }),
    },
  });
  await chooseMode(/Full access/);
  await app.refreshed(1);
  await waitFor(() =>
    assert.ok(
      notices().includes(t("permission.change.rejection.stale_revision")),
    ),
  );
  assert.equal(modeTrigger().disabled, false);
  assert.equal(modeStatus(), null);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(app.refreshes.length, 1);
});

test("a lost response asks to synchronize; Refresh releases a change the Host does not show", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: {
      [setModeCommand]: async () => {
        throw new Error("the response was lost");
      },
    },
  });
  await chooseMode(/Full access/);
  await app.refreshed(1);
  assert.equal(
    modeStatus(),
    `${t("permission.change.sync_required")}${t("permission.change.refresh")}`,
  );
  // That wait failing is the connection's to report.
  await act(async () => app.refreshes[0].reject(new Error("no view")));
  assert.equal(modeTrigger().disabled, true);
  await app.publish();
  // A snapshot with no trace of the change does not end it on its own.
  assert.equal(modeTrigger().disabled, true);
  fireEvent.click(
    screen.getByRole("button", { name: t("permission.change.refresh") }),
  );
  await app.refreshed(2);
  assert.equal(notices(), "");
  await act(async () => app.refreshes[1].resolve());
  await waitFor(() =>
    assert.ok(notices().includes(t("permission.change.not_confirmed"))),
  );
  assert.equal(modeStatus(), null);
  assert.equal(modeTrigger().disabled, false);
  assert.equal(app.sent.length, 1);
});

test("a committed view that cannot be read after an acceptance asks to synchronize", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: async () => accepted() },
  });
  await chooseMode(/Full access/);
  await app.refreshed(1);
  assert.equal(modeStatus(), t("permission.change.pending"));
  await act(async () => app.refreshes[0].reject(new Error("no view")));
  await app.refreshed(2);
  assert.equal(
    modeStatus(),
    `${t("permission.change.sync_required")}${t("permission.change.refresh")}`,
  );
  // The second wait is not this command's to report either.
  await act(async () => app.refreshes[1].reject(new Error("no view")));
  assert.equal(app.refreshes.length, 2);
  assert.equal(app.sent.length, 1);
});

async function answeredInNewerGeneration(ctx, settle) {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: () => reply.promise },
  });
  await chooseMode(/Full access/);
  assert.equal(modeTrigger().disabled, true);
  await app.connect("2");
  await app.openTask();
  // The new generation starts with no request of the old one.
  assert.equal(modeTrigger().disabled, false);
  assert.equal(modeStatus(), null);
  await act(async () => settle(reply));
  assert.equal(app.refreshes.length, 0);
  assert.equal(modeStatus(), null);
  assert.equal(modeTrigger().disabled, false);
  assert.equal(feedbackStore.get().entries["permission:3"], undefined);
  assert.equal(notices(), "");
}

test("a change accepted in a newer generation reads no committed view and shows nothing", (ctx) =>
  answeredInNewerGeneration(ctx, (reply) => reply.resolve(accepted())));

test("a change lost in a newer generation reads no committed view and shows nothing", (ctx) =>
  answeredInNewerGeneration(ctx, (reply) =>
    reply.reject(new Error("the old connection ended")),
  ));

test("a new security epoch keeps a change in flight, and its acceptance still counts", async (ctx) => {
  const reply = deferred();
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: () => reply.promise },
  });
  await chooseMode(/Full access/);
  // The Host replaced its content in the same generation: the store is
  // cleared, and the next snapshot comes with the new epoch.
  app.snapshot.securityEpoch = "2";
  await app.raise("onSecurityInvalidated", "2", "1");
  await app.publish();
  await waitFor(() => assert.equal(modeTrigger().disabled, true));
  assert.equal(modeStatus(), t("permission.change.pending"));
  await act(async () => reply.resolve(accepted()));
  await app.refreshed(1);
  Object.assign(app.source, {
    approvalMode: "full_access",
    approvalRevision: "2",
    approvalResult: { revision: "2", outcome: "completed", reason: null },
  });
  await app.publish();
  await act(async () => app.refreshes[0].resolve());
  assert.equal(modeStatus(), null);
  assert.equal(modeTrigger().disabled, false);
  assert.equal(feedbackStore.get().entries["permission:3"], undefined);
});

// The approval step of snapshot acceptance: it observes the
// request as the snapshot is accepted, before the commit that shows that
// snapshot, and after the account's step.

test("a request is observed as its snapshot is accepted, before the commit that shows it", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: async () => accepted() },
  });
  await chooseMode(/Full access/);
  await app.refreshed(1);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(modeStatus(), t("permission.change.pending"));
  const renamed = () =>
    /Renamed approval task/.test(
      document.querySelector(".titlebar-task")?.textContent ?? "",
    );
  let observed = null;
  const stop = feedbackStore.subscribe(() => {
    if (observed || feedbackStore.get().entries["permission:3"]) return;
    observed = {
      revision: snapshotStore.get()?.revision ?? null,
      renamed: renamed(),
      pending: modeStatus() === t("permission.change.pending"),
    };
  });
  try {
    Object.assign(app.source, {
      title: "Renamed approval task",
      approvalMode: "full_access",
      approvalRevision: "2",
      approvalResult: { revision: "2", outcome: "completed", reason: null },
    });
    await app.publish();
    await waitFor(() => assert.equal(renamed(), true));
  } finally {
    stop();
  }
  // The completed change ended its pending feedback with that snapshot
  // accepted and before any commit showed it: the change and the snapshot
  // render together.
  assert.deepEqual(observed, {
    revision: app.snapshot.revision,
    renamed: false,
    pending: true,
  });
  assert.equal(modeStatus(), null);
  assert.equal(modeTrigger().disabled, false);
});

test("the approval step follows the account's: its announcement is the one read", async (ctx) => {
  const app = await renderApp(ctx, {
    replies: { [setModeCommand]: async () => accepted() },
  });
  await chooseMode(/Full access/);
  await app.refreshed(1);
  await act(async () => app.refreshes[0].resolve());
  const order = [];
  let last = feedbackStore.get().announcement;
  const stop = feedbackStore.subscribe(() => {
    const next = feedbackStore.get().announcement;
    if (next && next !== last) order.push(next.status.id);
    last = next;
  });
  try {
    // One snapshot ends both: Metask ended the login, and another change
    // superseded this one.
    const account = app.snapshot.account;
    Object.assign(account, {
      state: "signed_out",
      actions: {
        cancel: false,
        retry: false,
        login: true,
        logout: false,
        clear: false,
      },
      unreachable: false,
      accountId: "",
      displayName: "",
      emailHint: "",
      phoneHint: "",
      errorCode: "metask_unauthorized",
      safeDiagnostic: "",
      avatarRevision: null,
    });
    Object.assign(account.summary, {
      operation: "idle",
      usageEligibility: "unknown",
      vipLevel: null,
    });
    Object.assign(account.summary.history, {
      availability: "unavailable",
      startDate: null,
      endDate: null,
      days: [],
      syncedAt: null,
      errorCode: "none",
      safeDiagnostic: "",
    });
    Object.assign(app.source, {
      approvalMode: "auto_review",
      approvalRevision: "3",
      approvalResult: { revision: "3", outcome: "completed", reason: null },
    });
    await app.publish();
  } finally {
    stop();
  }
  assert.deepEqual(order, [
    "account.error.metask_access",
    "permission.change.not_confirmed",
  ]);
  const announced = document.querySelector(".app-window > [role=status]");
  assert.equal(announced?.textContent, t("permission.change.not_confirmed"));
});

/** The Task, with its Run done, so that it could be compacted. */
async function renderIdleTask(ctx, replies, client) {
  const app = await renderApp(ctx, {
    task: {
      currentRunPhase: null,
      activeOperation: null,
      compactBlocker: null,
    },
    replies,
    client,
  });
  Object.assign(app.source.runs[0], {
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
  app.source.currentRunId = null;
  await app.publish();
  return app;
}

/**
 * Whether the Composer offers /compact as disabled: one of the readers of
 * taskMutationPending (the attachment removal is the other). Typing in the
 * Composer waits for views of its own; they are ended here.
 */
async function compactDisabled(app) {
  const input = screen.getByRole("combobox", { name: "" });
  fireEvent.change(input, { target: { value: "/compact" } });
  const option = await screen.findByRole("option", {
    name: /Compact context/,
  });
  const disabled = option.getAttribute("aria-disabled") === "true";
  fireEvent.change(input, { target: { value: "" } });
  await act(async () => {
    for (const gate of app.refreshes) gate.resolve();
  });
  return disabled;
}

test("the Renderer's own approval request holds the Task's other mutations", async (ctx) => {
  const reply = deferred();
  const app = await renderIdleTask(ctx, {
    [setModeCommand]: () => reply.promise,
  });
  assert.equal(await compactDisabled(app), false);
  await chooseMode(/Full access/);
  assert.equal(await compactDisabled(app), true);
  // Rejected: the request ends, and with it the hold.
  await act(async () =>
    reply.resolve({
      accepted: false,
      taskId: "3",
      approvalRevision: null,
      reason: "busy",
    }),
  );
  await waitFor(() => assert.equal(modeTrigger().disabled, false));
  assert.equal(await compactDisabled(app), false);
});

test("the Host's approval change holds the Task's other mutations", async (ctx) => {
  const app = await renderIdleTask(ctx);
  assert.equal(await compactDisabled(app), false);
  // A change this Renderer did not ask for (another window's).
  Object.assign(app.source, {
    availableApprovalModes: [],
    approvalChange: {
      revision: "2",
      targetMode: "full_access",
      state: "pending",
    },
  });
  await app.publish();
  assert.equal(await compactDisabled(app), true);
  Object.assign(app.source, {
    approvalMode: "full_access",
    approvalRevision: "2",
    approvalChange: null,
    approvalResult: { revision: "2", outcome: "completed", reason: null },
    availableApprovalModes: ["manual", "auto_review", "full_access"],
  });
  await app.publish();
  assert.equal(await compactDisabled(app), false);
  assert.deepEqual(app.sent, []);
});

/** An attachment of the Composer's draft, as the Host hands it over. */
const attachment = (letter) => ({
  token: letter.repeat(48),
  kind: "file",
  displayName: `${letter}.html`,
  sizeBytes: "3",
});

/**
 * The Task with two files added to its draft: `releases` records each
 * removal the Composer sent to the Host.
 */
async function renderDraftWithFiles(ctx, replies) {
  const releases = [];
  const app = await renderIdleTask(ctx, replies, {
    "attachments.add": () => ({
      run: async () => ({
        status: "ready",
        attachments: [attachment("a"), attachment("b")],
      }),
      handoff: (commit) => commit(),
      cancel: async () => ({ status: "cleaned", released: true }),
    }),
    "attachments.release": async (token) => {
      releases.push(token);
      return { released: true };
    },
  });
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Add to message" }));
  await user.click(await screen.findByRole("menuitem", { name: "Add files" }));
  await screen.findByRole("button", { name: "Remove a.html" });
  return { app, releases };
}

/** Removes a.html as a person would, and says whether the button let them. */
function removeFirstFile() {
  const remove = screen.getByRole("button", { name: "Remove a.html" });
  const enabled = !remove.disabled;
  fireEvent.click(remove);
  return enabled;
}

test("an approval change holds the Composer's attachment removal", async (ctx) => {
  const { app, releases } = await renderDraftWithFiles(ctx);
  // The Host shows a change this Renderer did not ask for.
  Object.assign(app.source, {
    availableApprovalModes: [],
    approvalChange: {
      revision: "2",
      targetMode: "full_access",
      state: "pending",
    },
  });
  await app.publish();
  assert.equal(removeFirstFile(), true);
  await act(async () => {});
  assert.deepEqual(releases, []);
  Object.assign(app.source, {
    approvalMode: "full_access",
    approvalRevision: "2",
    approvalChange: null,
    approvalResult: { revision: "2", outcome: "completed", reason: null },
    availableApprovalModes: ["manual", "auto_review", "full_access"],
  });
  await app.publish();
  assert.equal(removeFirstFile(), true);
  await waitFor(() => assert.deepEqual(releases, ["a".repeat(48)]));
});

test("the Renderer's own approval request holds the Composer's attachment removal", async (ctx) => {
  const reply = deferred();
  const { releases } = await renderDraftWithFiles(ctx, {
    [setModeCommand]: () => reply.promise,
  });
  await chooseMode(/Full access/);
  assert.equal(removeFirstFile(), true);
  await act(async () => {});
  assert.deepEqual(releases, []);
  await act(async () =>
    reply.resolve({
      accepted: false,
      taskId: "3",
      approvalRevision: null,
      reason: "busy",
    }),
  );
  await waitFor(() => assert.equal(modeTrigger().disabled, false));
  assert.equal(removeFirstFile(), true);
  await waitFor(() => assert.deepEqual(releases, ["a".repeat(48)]));
});

// The answer to a permission request (ApprovalPanel).

async function renderRequest(ctx, replies) {
  const app = await renderApp(ctx, {
    task: { currentRunPhase: "waiting_ui", pendingUi: permissionRequest() },
    replies,
  });
  Object.assign(app.source.runs[0], {
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
  });
  await app.publish();
  await screen.findByRole("button", { name: "Allow once" });
  return app;
}

const allowOnce = () => screen.queryByRole("button", { name: "Allow once" });
const responseStatus = () =>
  document
    .querySelector(".approval-frame [data-phase]")
    ?.getAttribute("data-phase") ?? null;

test("an answer is sent once and waits for the snapshot that settles the request", async (ctx) => {
  const reply = deferred();
  const app = await renderRequest(ctx, {
    [respondCommand]: () => reply.promise,
  });
  fireEvent.click(allowOnce());
  assert.deepEqual(app.sent, [
    [
      respondCommand,
      {
        taskId: "3",
        runId: "7",
        requestId: "11",
        kind: "permission",
        permission: "allow_once",
      },
    ],
  ]);
  await waitFor(() => assert.equal(responseStatus(), "sending"));
  assert.equal(allowOnce().disabled, true);
  fireEvent.click(allowOnce());
  assert.equal(app.sent.length, 1);
  await act(async () =>
    reply.resolve({ taskId: "3", runId: "7", requestId: "11", answered: true }),
  );
  await app.refreshed(1);
  assert.equal(responseStatus(), "awaiting_snapshot");
  await act(async () => app.refreshes[0].resolve());
  // A snapshot that still lists the request keeps it answered and locked.
  await app.publish();
  assert.equal(responseStatus(), "awaiting_snapshot");
  assert.equal(allowOnce().disabled, true);
  Object.assign(app.source, { pendingUi: null, currentRunPhase: "running" });
  Object.assign(app.source.runs[0], {
    phase: "running",
    activity: { kind: "starting" },
  });
  await app.publish();
  await waitFor(() => assertNotShown(allowOnce(), "the request"));
  assert.equal(app.sent.length, 1);
});

test("a failed answer says so and can be given again", async (ctx) => {
  let failing = true;
  const app = await renderRequest(ctx, {
    [respondCommand]: async () => {
      if (failing) throw new Error("not delivered");
      return { taskId: "3", runId: "7", requestId: "11", answered: true };
    },
  });
  fireEvent.click(allowOnce());
  await app.refreshed(1);
  await waitFor(() => assert.equal(responseStatus(), "failed"));
  assert.equal(
    document
      .querySelector(".approval-frame [data-phase]")
      ?.getAttribute("role"),
    "alert",
  );
  // The wait after a failure is the connection's to report.
  await act(async () => app.refreshes[0].reject(new Error("no view")));
  assert.equal(allowOnce().disabled, false);
  failing = false;
  fireEvent.click(allowOnce());
  await app.refreshed(2);
  assert.equal(app.sent.length, 2);
  assert.equal(responseStatus(), "awaiting_snapshot");
});

// The answer and the connection's generation: the Host's state is
// what counts. A new generation starts with no answer of an older one, so
// a request the Host still shows can be answered again, and an older
// answer's late result changes nothing.

const answered = () => ({
  taskId: "3",
  runId: "7",
  requestId: "11",
  answered: true,
});

/**
 * Lets an older answer's result run its whole course (its outcome, the
 * stale rejection and the continuation's return, a few microtasks) before
 * the test says nothing changed: one macrotask comes after all of them.
 */
const settled = () =>
  act(() => new Promise((resolve) => setTimeout(resolve, 0)));

async function answerThenReconnect(ctx, replies) {
  let call = 0;
  const app = await renderRequest(ctx, {
    [respondCommand]: () => replies[call++].promise,
  });
  fireEvent.click(allowOnce());
  await waitFor(() => assert.equal(responseStatus(), "sending"));
  await app.connect("2");
  await app.openTask();
  await waitFor(() => assert.ok(allowOnce(), "the Host still shows it"));
  return app;
}

test("an answer sent in an older generation holds nothing in the new one: the request the Host still shows can be answered again", async (ctx) => {
  const replies = [deferred(), deferred()];
  const app = await answerThenReconnect(ctx, replies);
  assert.equal(responseStatus(), null);
  assert.equal(allowOnce().disabled, false);
  // The older answer is accepted late: it reads no committed view and
  // changes nothing.
  const waits = app.refreshes.length;
  await act(async () => replies[0].resolve(answered()));
  await settled();
  assert.equal(responseStatus(), null);
  assert.equal(allowOnce().disabled, false);
  assert.equal(app.refreshes.length, waits);
  fireEvent.click(allowOnce());
  await waitFor(() => assert.equal(responseStatus(), "sending"));
  assert.equal(
    app.sent.filter(([command]) => command === respondCommand).length,
    2,
  );
  await act(async () => replies[1].resolve(answered()));
  await app.refreshed(waits + 1);
  assert.equal(responseStatus(), "awaiting_snapshot");
});

test("an answer that fails in an older generation shows no failure in the new one", async (ctx) => {
  const replies = [deferred()];
  const app = await answerThenReconnect(ctx, replies);
  const waits = app.refreshes.length;
  await act(async () =>
    replies[0].reject(new Error("the old connection ended")),
  );
  await settled();
  assert.equal(responseStatus(), null);
  assert.equal(allowOnce().disabled, false);
  assert.equal(app.refreshes.length, waits);
});

test("a new security epoch keeps an answer in flight, and its acceptance still counts", async (ctx) => {
  const reply = deferred();
  const app = await renderRequest(ctx, {
    [respondCommand]: () => reply.promise,
  });
  fireEvent.click(allowOnce());
  await waitFor(() => assert.equal(responseStatus(), "sending"));
  app.snapshot.securityEpoch = "2";
  await app.raise("onSecurityInvalidated", "2", "1");
  await app.publish();
  await waitFor(() => assert.equal(responseStatus(), "sending"));
  const waits = app.refreshes.length;
  await act(async () => reply.resolve(answered()));
  await app.refreshed(waits + 1);
  assert.equal(responseStatus(), "awaiting_snapshot");
  assert.equal(allowOnce().disabled, true);
});

test("an answer to a request the accepted snapshot no longer has is not sent, even before that snapshot renders", async (ctx) => {
  const app = await renderRequest(ctx, {
    [respondCommand]: async () => ({
      taskId: "3",
      runId: "7",
      requestId: "11",
      answered: true,
    }),
  });
  const button = allowOnce();
  // The Host settled the request without this person (an automatic review,
  // or a scheduled run's deadline), and the person answers it on the panel
  // still shown: the snapshot is accepted, not yet rendered.
  Object.assign(app.source, { pendingUi: null, currentRunPhase: "running" });
  Object.assign(app.source.runs[0], {
    phase: "running",
    activity: { kind: "starting" },
  });
  let clickedShown = null;
  await act(() => {
    app.accept();
    clickedShown = button.isConnected && allowOnce() === button;
    fireEvent.click(button);
  });
  // The click reached the panel of the commit before that snapshot.
  assert.equal(clickedShown, true);
  assert.deepEqual(app.sent, []);
  await waitFor(() => assertNotShown(allowOnce(), "the request"));
  assert.deepEqual(app.sent, []);
});

test("a ManageScheduledTasks card shows the plan the Host previewed, before and after", async (ctx) => {
  const plan = {
    id: "7",
    title: "AI news",
    instruction: "Summarize the news.",
    schedule: { kind: "daily", time: "09:00" },
    timezone: "Asia/Shanghai",
    nextRun: "2026-12-17T09:00+08:00",
    model: "DeepSeek V3",
    approvalMode: "auto_review",
  };
  const request = {
    ...permissionRequest(),
    toolNamespace: "host",
    tool: "ManageScheduledTasks",
    toolBinding: "host:ManageScheduledTasks",
    args: '{"action":"update"}',
    presentation: {
      kind: "scheduled_tasks",
      action: "update",
      task: plan,
      after: {
        schedule: { kind: "daily", time: "10:00" },
        timezone: "Asia/Shanghai",
        nextRun: "2026-12-17T10:00+08:00",
      },
    },
  };
  const app = await renderApp(ctx, {
    task: { currentRunPhase: "waiting_ui", pendingUi: request },
  });
  Object.assign(app.source.runs[0], {
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
  });
  await app.publish();
  await screen.findByText("Change a scheduled task");
  const card = document.querySelector(".scheduled-tool-card");
  assert.ok(card, "the plan is shown");
  assert.match(card.textContent, /AI news/);
  assert.match(card.textContent, /09:00 → .*10:00/);
  assert.match(card.textContent, /2026-12-17 10:00/);
  assert.match(card.textContent, /DeepSeek V3/);
  assert.equal(
    screen.queryByRole("button", { name: /Always allow|for this task/i }),
    null,
  );
});

test("a separate Task's card shows all it starts with, is the user's in automatic review, and takes no allow before that", async (ctx) => {
  const instruction = `Find three venues.\n${"Name, address, price. ".repeat(200)}END`;
  const request = {
    ...permissionRequest(),
    toolNamespace: "host",
    tool: "SeparateTask",
    toolBinding: "host:SeparateTask",
    args: '{"action":"start"}',
    // The Host offers no allow before the card says what for.
    availableChoices: ["deny_once"],
  };
  const app = await renderApp(ctx, {
    task: {
      currentRunPhase: "waiting_ui",
      pendingUi: request,
      approvalMode: "auto_review",
      permissionReviewDelegated: true,
      permissionReviewState: "needs_user",
      permissionReviewExplanation: {
        cause: "unverifiable_target",
        reason: null,
      },
    },
  });
  Object.assign(app.source.runs[0], {
    phase: "waiting_ui",
    activity: { kind: "waiting_user" },
  });
  await app.publish();
  const button = (name) => screen.queryByRole("button", { name });
  await waitFor(() => assert.ok(button("Deny") !== null, "the request shows"));
  assertNotShown(button("Allow once"), "an allow");

  app.source.pendingUi = {
    ...request,
    availableChoices: ["deny_once", "allow_once"],
    presentation: {
      kind: "separate_task",
      title: "Venues",
      instruction,
      folder: null,
    },
  };
  await app.publish();
  await screen.findByText("Start a separate task");
  const card = document.querySelector(".scheduled-tool-card");
  assert.match(card.textContent, /Title Venues/);
  assert.match(card.textContent, /Folder A new one/);
  assert.ok(card.textContent.includes(instruction), "the brief is whole");
  assert.match(card.textContent, /Same model and approval mode as here/);
  assert.equal(button("Allow once")?.disabled, false);
  // Nothing was handed over to the user: no reviewer was to have it.
  assertNotShown(
    screen.queryByText(t("approval.handoff.unverifiable_target")),
    "a handover",
  );
});

test("a turn leads to the Task it started, and that one back; one that is gone leads nowhere", async (ctx) => {
  const app = await renderApp(ctx);
  const child = {
    ...structuredClone(app.source),
    id: "9",
    title: "Venues",
    recentOrder: "90",
    startedBy: { taskId: "3", runId: app.source.runs[0].id },
  };
  app.snapshot.tasks.push(child);
  await app.publish();
  const row = () => document.querySelector(".started-task");
  const from = () => document.querySelector(".started-from");
  await waitFor(() => assert.ok(row(), "the turn's row is shown"));
  assert.equal(row().textContent, "Venues");
  assertNotShown(from(), "an origin of a Task the user started");

  await act(async () => fireEvent.click(row()));
  await app.publish();
  await waitFor(() => assert.ok(from(), "the origin is shown"));
  assert.equal(from().textContent, "From Approval task");
  assertNotShown(row(), "a row of another Task's turn");
  await act(async () => fireEvent.click(from()));
  app.snapshot.tasks.splice(app.snapshot.tasks.indexOf(child), 1);
  await app.publish();
  await waitFor(() =>
    assert.ok(document.getElementById("task-approval-mode-3")),
  );
  assertNotShown(row(), "a deleted Task's row");
});
