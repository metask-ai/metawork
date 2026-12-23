import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement, StrictMode } from "react";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import {
  customModelsUnavailableNotice,
  modelSetupNotice,
  signInBanner,
  signInFailure,
} from "../frontend/src/stores/model-setup.ts";
import { accountReasonMessageId } from "../frontend/src/i18n/account-error.ts";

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
const { BridgeClient, BridgeCommandTimeoutError } = await vite.ssrLoadModule(
  "/src/services/client.ts",
);
const { ScheduledTaskRequests } = await vite.ssrLoadModule(
  "/src/services/requests/scheduled-tasks.ts",
);
const { AccountRequests } = await vite.ssrLoadModule(
  "/src/services/requests/account.ts",
);
const { ModelRequests } = await vite.ssrLoadModule(
  "/src/services/requests/models.ts",
);
const { TaskRequests } = await vite.ssrLoadModule(
  "/src/services/requests/tasks.ts",
);
const { snapshotStore } = await vite.ssrLoadModule("/src/stores/snapshot.ts");
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

// The settings the Host keeps; the Renderer stores none of them.
let hostSettings;
let settingsUpdates;
let settingsAccepted;

test.beforeEach(() => {
  hostSettings = {
    displayLanguage: null,
    automaticErrorReports: true,
    modelSetupIntroduced: false,
    available: true,
  };
  settingsUpdates = [];
  settingsAccepted = true;
  window.localStorage.clear();
  window.sessionStorage.clear();
});
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function signedOut() {
  const snapshot = structuredClone(fixture);
  snapshot.tasks = [];
  snapshot.capabilities.automaticWorkspaces = true;
  snapshot.capabilities.customProviderManagement = true;
  snapshot.capabilities.customProviderSecretCapture = true;
  snapshot.capabilities.customModelTest = true;
  Object.assign(snapshot.account, {
    state: "signed_out",
    actions: {
      cancel: false,
      retry: false,
      login: false,
      logout: false,
      clear: false,
    },
    unreachable: false,
    attempt: null,
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
  });
  Object.assign(snapshot.models, {
    availability: "needs_authentication",
    defaultSelection: null,
    defaultSelectionDisplayName: null,
    customProviders: [],
  });
  Object.assign(snapshot.models.providers[0], {
    catalogState: "needs_authentication",
    models: [],
    principalRef: "",
    sourceGeneration: "0",
    catalogGeneration: "0",
  });
  Object.assign(snapshot.newTaskAdmission, { available: true, reason: "none" });
  return snapshot;
}

function classify(snapshot, extra = {}) {
  return modelSetupNotice({
    account: snapshot.account,
    models: snapshot.models,
    admission: snapshot.newTaskAdmission,
    selected: snapshot.models.defaultSelection,
    valid: false,
    hasReadyModels: false,
    customProvidersAvailable: true,
    schedulesAvailable: true,
    ...extra,
  });
}

function customModels() {
  const state = signedOut();
  const model = {
    ...structuredClone(fixture.models.providers[0].models[0]),
    testStatus: "connected",
    ready: true,
  };
  state.models.availability = "ready";
  state.models.customProviders = [
    {
      id: "custom-1",
      builtinProviderId: null,
      displayName: "Own model service",
      protocol: "openai_chat_completions",
      normalizedBaseUrl: "http://127.0.0.1:8080/v1/chat/completions",
      state: "ready",
      credentialStatus: "ready",
      enabled: true,
      models: [model],
      providerRevision: "1",
      sourceGeneration: "1",
      catalogGeneration: "1",
    },
  ];
  state.models.defaultSelection = { sourceId: "custom-1", modelId: model.id };
  Object.assign(state.newTaskAdmission, { available: true, reason: "none" });
  return state;
}

async function renderApp(
  ctx,
  snapshot = signedOut(),
  { strict = false, locale = "en-US", generation = "1" } = {},
) {
  let revision;
  let notification;
  const calls = {
    login: 0,
    cancel: 0,
    refresh: 0,
    create: 0,
    input: 0,
    select: 0,
  };
  // The Host keeps drafts across remounts, as Product Control does on disk.
  const drafts = new Map();
  const draftKey = (slot) =>
    `${slot.kind}:${slot.taskId ?? slot.project ?? slot.operationId}`;
  for (const [name, fn] of Object.entries({
    describeDrafts: async () => ({
      available: true,
      store: "c".repeat(32),
      tasks: [...drafts.keys()]
        .filter((key) => key.startsWith("task:"))
        .map((key) => key.slice(5)),
      projects: [...drafts.keys()]
        .filter((key) => key.startsWith("new:"))
        .map((key) => key.slice(4)),
      handoffs: [],
    }),
    readDraft: async (slot) =>
      drafts.has(draftKey(slot))
        ? { state: "ready", value: structuredClone(drafts.get(draftKey(slot))) }
        : { state: "missing", value: null },
    writeDraft: async (slot, value) => {
      if (value === null) drafts.delete(draftKey(slot));
      else drafts.set(draftKey(slot), structuredClone(value));
      return value === null ? "removed" : "saved";
    },
    importLegacyDrafts: async () => new Map(),
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: (consume) => {
      notification = consume;
      return () => {};
    },
    onAppRevision: (callback) => {
      revision = callback;
      return () => {};
    },
    connect: async () => generation,
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => productStateFixture(snapshot, scope),
    describeSettings: async () => ({ ...hostSettings }),
    updateSettings: async (change) => {
      settingsUpdates.push(change);
      if (settingsAccepted) Object.assign(hostSettings, change);
      return { accepted: settingsAccepted, settings: { ...hostSettings } };
    },
    importLegacySettings: async () => ({
      accepted: true,
      settings: { ...hostSettings },
    }),
    "account.beginLogin": async () => {
      calls.login++;
      snapshot.account.state = "authorizing";
      snapshot.account.actions.cancel = true;
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      return { accepted: true, errorCode: "none", attemptId: "login-1" };
    },
    "account.cancelOperation": async () => {
      calls.cancel++;
      snapshot.account.state = "signed_out";
      snapshot.account.actions.cancel = false;
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      return { accepted: true, errorCode: "none", attemptId: null };
    },
    "models.refreshCatalog": async () => {
      calls.refresh++;
      return { accepted: true, errorCode: "none", attemptId: null };
    },
    "tasks.create": async () => {
      calls.create++;
      throw new Error("Unexpected create");
    },
    "tasks.sendInput": async () => {
      calls.input++;
      throw new Error("Unexpected send");
    },
    "tasks.selectModel": async () => {
      calls.select++;
      throw new Error("Unexpected selection");
    },
  }))
    if (name.startsWith("account."))
      ctx.mock.method(
        AccountRequests.prototype,
        name.slice("account.".length),
        fn,
      );
    else if (name.startsWith("models."))
      ctx.mock.method(
        ModelRequests.prototype,
        name.slice("models.".length),
        fn,
      );
    else if (name.startsWith("tasks."))
      ctx.mock.method(TaskRequests.prototype, name.slice("tasks.".length), fn);
    else ctx.mock.method(BridgeClient.prototype, name, fn);
  const element = createElement(
    I18nContext.Provider,
    {
      value: {
        locale,
        setLocale() {},
        t: (id, values) => translate(locale, id, values),
      },
    },
    createElement(App),
  );
  const mount = () =>
    render(strict ? createElement(StrictMode, null, element) : element);
  const view = mount();
  await waitFor(() =>
    assert.ok(
      document.querySelector(".composer-model-notice") ||
        hostSettings.modelSetupIntroduced,
    ),
  );
  return {
    snapshot,
    calls,
    view,
    notification: async (target) => {
      await act(async () => notification(target));
    },
    mount,
    publish: async () => {
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      await act(async () =>
        revision(snapshot.revision, snapshot.securityEpoch ?? "1"),
      );
    },
  };
}

test("schedule timeout refreshes canonical state once without replaying the mutation", async (ctx) => {
  const snapshot = customModels();
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  snapshot.scheduledTasks = [];
  await renderApp(ctx, snapshot);
  let mutations = 0;
  let reads = 0;
  ctx.mock.method(ScheduledTaskRequests.prototype, "create", async () => {
    mutations++;
    throw new BridgeCommandTimeoutError("metawork.scheduledTasks.create", 10);
  });
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    reads++;
    return productStateFixture(snapshot, scope);
  });
  fireEvent.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  fireEvent.click(await screen.findByRole("button", { name: "New" }));
  fireEvent.change(screen.getByLabelText("Name"), {
    target: { value: "Work summary" },
  });
  fireEvent.change(screen.getByLabelText("Instruction"), {
    target: { value: "Summarize work" },
  });
  const before = reads;
  fireEvent.click(screen.getByRole("button", { name: "Confirm" }));
  await waitFor(() =>
    assert.match(document.body.textContent, /result is unconfirmed/),
  );
  assert.ok(reads > before);
  assert.equal(mutations, 1);
  assert.ok(screen.getByRole("dialog", { name: "New schedule" }));
});

// Run now opens the Task it started.

/** A schedule state with the fixture's project and Task, and one schedule. */
function runNowState() {
  const snapshot = customModels();
  snapshot.workspaces = structuredClone(fixture.workspaces);
  snapshot.tasks = structuredClone(fixture.tasks);
  Object.assign(snapshot.capabilities, {
    scheduledTasks: true,
    scheduledTaskPersistence: true,
    scheduledTaskPersistenceHealth: "ready",
  });
  const model = snapshot.models.customProviders[0].models[0];
  snapshot.scheduledTasks = [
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
        modelRef: { sourceId: "custom-1", modelId: model.id },
        sourceGeneration: "1",
        protocol: "openai_chat_completions",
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
  return snapshot;
}

/**
 * Run now as the Host answers it: Task 9 starts and the reply names it.
 * The reply waits for `answer()`.
 */
function runNowHost(ctx, snapshot) {
  let answer;
  const replied = new Promise((resolve) => {
    answer = resolve;
  });
  ctx.mock.method(ScheduledTaskRequests.prototype, "runNow", async (id) => {
    await replied;
    snapshot.tasks.push({
      ...structuredClone(fixture.tasks[0]),
      id: "9",
      title: "Scheduled run",
    });
    snapshot.revision = String(BigInt(snapshot.revision) + 1n);
    return { scheduledTaskId: id, taskId: "9", accepted: true };
  });
  return {
    /**
     * The reply, then the view committed after it, which lists Task 9, and
     * one more turn for what the page does with it.
     */
    async confirm() {
      await act(async () => answer());
      await waitFor(() =>
        assert.equal(
          snapshotStore.get()?.taskIndex.some((task) => task.id === "9"),
          true,
          "the committed view lists Task 9",
        ),
      );
      await act(() => new Promise((resolve) => setTimeout(resolve, 0)));
    },
  };
}

const openedTask = (id) =>
  document.querySelector(
    `.task-list [data-task-id="${id}"][aria-current="page"]`,
  ) !== null;

test("Run now opens the Task it started once the Host has confirmed it", async (ctx) => {
  const snapshot = runNowState();
  await renderApp(ctx, snapshot);
  const host = runNowHost(ctx, snapshot);
  fireEvent.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  fireEvent.click(await screen.findByRole("button", { name: "Run now" }));
  assert.equal(openedTask("9"), false);
  assert.ok(screen.getByRole("button", { name: "New" }), "still on the page");
  await host.confirm();
  assert.equal(openedTask("9"), true, "Task 9 opened");
  assert.equal(
    screen.queryByRole("button", { name: "New" }) === null,
    true,
    "the scheduled tasks page is still shown",
  );
});

test("Run now confirmed after the person went to another page leaves them there", async (ctx) => {
  const snapshot = runNowState();
  await renderApp(ctx, snapshot);
  const host = runNowHost(ctx, snapshot);
  fireEvent.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  fireEvent.click(await screen.findByRole("button", { name: "Run now" }));
  fireEvent.click(screen.getByRole("button", { name: "Plugins" }));
  await waitFor(() =>
    assert.equal(
      screen.queryByRole("button", { name: "Run now" }) === null,
      true,
      "the scheduled tasks page is still shown",
    ),
  );
  await host.confirm();
  assert.equal(openedTask("9"), false, "Task 9 opened");
  assert.equal(
    screen.queryByRole("button", { name: "Run now" }) === null,
    true,
    "back on the scheduled tasks page",
  );
});

test("Run now confirmed while Settings is open leaves the person on the page", async (ctx) => {
  const snapshot = runNowState();
  await renderApp(ctx, snapshot);
  const host = runNowHost(ctx, snapshot);
  const user = userEvent.setup({ document });
  fireEvent.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  fireEvent.click(await screen.findByRole("button", { name: "Run now" }));
  await user.click(
    screen.getByRole("button", {
      name: "Sign in · Account and application menu",
    }),
  );
  await user.click(
    await screen.findByRole("menuitem", { name: "Settings", exact: true }),
  );
  const settings = await screen.findByRole("dialog", { name: "Settings" });
  await host.confirm();
  fireEvent.keyDown(settings, { key: "Escape" });
  await waitFor(() =>
    assert.equal(
      screen.queryByRole("dialog", { name: "Settings" }) === null,
      true,
      "Settings closed",
    ),
  );
  assert.equal(openedTask("9"), false, "Task 9 opened");
  assert.ok(
    screen.getByRole("button", { name: "Run now" }),
    "the scheduled tasks page",
  );
});

test("notification selects a real Task after canonical refresh and ignores old generations", async (ctx) => {
  const snapshot = customModels();
  snapshot.workspaces = structuredClone(fixture.workspaces);
  snapshot.tasks = structuredClone(fixture.tasks);
  snapshot.capabilities.scheduledTasks = true;
  snapshot.capabilities.scheduledTaskPersistence = true;
  snapshot.capabilities.scheduledTaskPersistenceHealth = "ready";
  snapshot.scheduledTasks = [];
  const app = await renderApp(ctx, snapshot, { generation: "2" });
  fireEvent.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  await screen.findByRole("button", { name: "New" });
  let reads = 0;
  ctx.mock.method(BridgeClient.prototype, "fetchSnapshot", async (scope) => {
    reads++;
    return productStateFixture(snapshot, scope);
  });
  await app.notification({ generation: "2", taskId: fixture.tasks[0].id });
  await waitFor(() =>
    assert.equal(screen.queryByRole("button", { name: "New" }), null),
  );
  await waitFor(() =>
    assert.ok(
      document.querySelector(
        '.task-list [data-task-id="3"][aria-current="page"]',
      ),
    ),
  );
  assert.ok(reads > 0);
  assert.equal(app.calls.create, 0);
  assert.equal(app.calls.input, 0);
  fireEvent.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  await screen.findByRole("button", { name: "New" });
  const before = reads;
  await app.notification({ generation: "1", taskId: fixture.tasks[0].id });
  assert.ok(screen.getByRole("button", { name: "New" }));
  assert.equal(reads, before);
});

test("unconfigured and expired-login states have different recovery actions", () => {
  const state = signedOut();
  assert.deepEqual(classify(state), { reason: "required", action: "start" });
  state.models.defaultSelection = fixture.models.defaultSelection;
  assert.deepEqual(classify(state), { reason: "sign_in", action: "login" });
  assert.equal(classify(state, { valid: true }), null);
});

test("a retained Metask choice explains authorization before generic admission failures", () => {
  const state = signedOut();
  state.models.defaultSelection = structuredClone(
    fixture.models.defaultSelection,
  );
  assert.deepEqual(classify(state), { reason: "sign_in", action: "login" });
  state.account.state = "checking";
  assert.deepEqual(classify(state), { reason: "checking", action: null });
  state.account.state = "authorizing";
  state.account.actions.cancel = true;
  assert.deepEqual(classify(state), {
    reason: "authorizing",
    action: "cancel",
  });
  state.account.state = "authenticated";
  state.models.providers[0].catalogState = "ready";
  assert.deepEqual(classify(state), {
    reason: "model_unavailable",
    action: "models",
  });
  const custom = customModels();
  assert.deepEqual(classify(custom), {
    reason: "model_unavailable",
    action: "models",
  });
});

test("logout with retained official selection offers login after remount and preserves the draft", async (ctx) => {
  const state = structuredClone(fixture);
  state.tasks = [];
  const selected = structuredClone(state.models.defaultSelection);
  const app = await renderApp(ctx, state, { locale: "zh-CN" });
  const next = signedOut();
  next.models.defaultSelection = selected;
  state.account = next.account;
  state.models = next.models;
  state.newTaskAdmission = next.newTaskAdmission;
  await app.publish();
  await screen.findByRole("button", { name: "登录 Metask", exact: true });
  assert.ok(!screen.queryByRole("dialog"));
  app.view.unmount();
  app.mount();
  const login = await screen.findByRole("button", {
    name: "登录 Metask",
    exact: true,
  });
  assert.match(
    document.querySelector(".composer-model-notice").textContent,
    /登录 Metask 后可使用此模型/,
  );
  assert.ok(!screen.queryByRole("dialog"));
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, { target: { value: "退出登录后继续写的草稿" } });
  assert.equal(
    screen.getByRole("button", { name: "发送", exact: true }).disabled,
    true,
  );
  fireEvent.click(login);
  await waitFor(() => assert.equal(app.calls.login, 1));
  await screen.findByRole("button", { name: "取消登录", exact: true });
  assert.equal(textarea.value, "退出登录后继续写的草稿");
  assert.deepEqual(state.models.defaultSelection, selected);
  assert.equal(app.calls.create, 0);
  assert.equal(app.calls.select, 0);
});

test("signed-out model guidance explains authorization without duplicating the recent Account error", () => {
  const state = signedOut();
  state.account.errorCode = "metask_service_unavailable";
  assert.deepEqual(classify(state), { reason: "sign_in", action: "login" });
  state.account.errorCode = "credential_store_read_failed";
  assert.deepEqual(classify(state), { reason: "sign_in", action: "login" });
});

/** The person's own sign-in, as the Host records its attempt. */
function ownSignIn(account, id, outcome, errorCode) {
  return {
    ...account,
    errorCode,
    attempt: {
      id,
      action: "begin_login",
      outcome,
      errorCode,
      safeDiagnostic: "",
    },
  };
}

test("a failed sign-in of the person's says so with its reason; a background renewal never shows", () => {
  const state = signedOut();
  state.models.defaultSelection = structuredClone(
    fixture.models.defaultSelection,
  );
  const notice = classify(state);
  assert.deepEqual(notice, { reason: "sign_in", action: "login" });
  for (const code of [
    "metask_rate_limited",
    "metask_service_unavailable",
    "deadline_exceeded",
    "credential_store_write_denied",
    "credential_store_write_failed",
  ])
    assert.deepEqual(
      signInBanner(ownSignIn(state.account, "7", "failed", code), notice, null),
      {
        kind: "signed_out",
        failure: { own: true, code, attemptId: "7" },
        dismissible: null,
      },
      code,
    );
  // Signed in, a renewal that cannot reach Metask is no sign-in failure:
  // the Host keeps the login and records no attempt for it.
  const signedIn = {
    ...structuredClone(fixture.account),
    state: "authenticated",
    errorCode: "metask_service_unavailable",
    unreachable: true,
    attempt: null,
  };
  assert.equal(signInFailure(signedIn), null);
  assert.equal(signInBanner(signedIn, null, null), null);
  // A login the Host ended says why, with no title of a failed sign-in.
  assert.deepEqual(
    signInBanner(
      { ...state.account, errorCode: "token_refresh_failed", attempt: null },
      notice,
      null,
    ),
    {
      kind: "signed_out",
      failure: { own: false, code: "token_refresh_failed", attemptId: null },
      dismissible: null,
    },
  );
  // A cancelled sign-in is no failure.
  assert.deepEqual(
    signInBanner(
      ownSignIn(state.account, "8", "cancelled", "user_cancelled"),
      notice,
      null,
    ),
    { kind: "signed_out", failure: null, dismissible: null },
  );
  // A sign-out that could not clear the store is its own result, not why
  // the account is signed out.
  assert.equal(
    signInFailure({
      ...state.account,
      errorCode: "credential_store_delete_denied",
      attempt: {
        id: "9",
        action: "logout",
        outcome: "failed",
        errorCode: "credential_store_delete_denied",
        safeDiagnostic: "",
      },
    }),
    null,
  );
  state.account.state = "authorizing";
  state.account.actions.cancel = true;
  assert.deepEqual(signInBanner(state.account, classify(state), null), {
    kind: "authorizing",
    cancel: true,
  });
});

test("with a model of the person's own, only their failed sign-in shows, until dismissed", () => {
  const custom = customModels();
  const notice = classify(custom, { valid: true });
  assert.equal(notice, null);
  const failed = ownSignIn(
    custom.account,
    "3",
    "failed",
    "oauth_callback_rejected",
  );
  assert.deepEqual(signInBanner(failed, notice, null), {
    kind: "signed_out",
    failure: { own: true, code: "oauth_callback_rejected", attemptId: "3" },
    dismissible: "3",
  });
  assert.equal(signInBanner(failed, notice, "3"), null);
  // The next failed sign-in shows again.
  assert.equal(
    signInBanner(
      ownSignIn(custom.account, "4", "failed", "oauth_callback_rejected"),
      notice,
      "3",
    ).dismissible,
    "4",
  );
  // No sign-in of theirs failed: nothing to say while no Metask model is needed.
  assert.equal(
    signInBanner(
      { ...custom.account, errorCode: "token_refresh_failed" },
      notice,
      null,
    ),
    null,
  );
});

test("each reason the account view can carry is said; a refused command's code is not", () => {
  for (const code of [
    "operation_in_progress",
    "metask_platform_unsupported",
    "generation_mismatch",
    "none",
    "user_cancelled",
  ])
    assert.equal(accountReasonMessageId(code, "macos"), null, code);
  for (const code of [
    "invalid_state",
    "metask_token_invalid",
    "metask_protocol_invalid",
    "recovery_state_invalid",
    "account_operation_failed",
    "local_resource_exhausted",
  ])
    assert.equal(
      accountReasonMessageId(code, "macos"),
      "account.error.generic",
      code,
    );
  assert.equal(
    accountReasonMessageId("oauth_bind_failed", "windows"),
    "account.error.bind",
  );
  assert.equal(
    accountReasonMessageId("oauth_callback_rejected", "linux"),
    "account.error.authorization",
  );
  assert.equal(
    accountReasonMessageId("metask_service_unavailable", "linux"),
    "account.feedback.service_unavailable",
  );
  assert.equal(
    accountReasonMessageId("credential_store_write_denied", "macos"),
    "account.feedback.credential_denied_macos",
  );
});

test("a sign-in the store refused says why under the input, read out once (#653)", async (ctx) => {
  hostSettings.modelSetupIntroduced = true;
  const state = signedOut();
  state.models.defaultSelection = structuredClone(
    fixture.models.defaultSelection,
  );
  state.account.actions.login = true;
  const app = await renderApp(ctx, state);
  const notice = () =>
    document.querySelector(".composer-bar .composer-sign-in-notice");
  const text = (id) => translate("en-US", id);
  await waitFor(() =>
    assert.match(notice()?.textContent ?? "", /Sign in with Metask to use/),
  );
  // The sign-in notice stands in the model notice's place, once.
  assert.equal(document.querySelectorAll(".composer-model-notice").length, 1);
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(
    within(notice()).getByRole("button", { name: "Sign in with Metask" }),
  );
  await waitFor(() =>
    assert.match(notice()?.textContent ?? "", /Complete sign-in/),
  );
  assert.ok(within(notice()).getByRole("button", { name: "Cancel sign-in" }));

  // The browser said yes; the store refused to keep the sign-in.
  const code = "credential_store_write_denied";
  Object.assign(state.account, {
    state: "signed_out",
    actions: { ...state.account.actions, cancel: false, login: true },
    errorCode: code,
    attempt: {
      id: "login-1",
      action: "begin_login",
      outcome: "failed",
      errorCode: code,
      safeDiagnostic: "",
    },
  });
  await app.publish();
  // jsdom names no platform: the store is the system's.
  const reason = text(accountReasonMessageId(code, "linux"));
  await waitFor(() => assert.ok(notice()?.textContent.includes(reason)));
  assert.ok(notice().textContent.includes(text("account.sign_in_incomplete")));
  assert.ok(!notice().textContent.includes(text("model_setup.sign_in")));
  const live = document.querySelector(".app-window > [role=status]");
  assert.equal(
    live.textContent,
    translate("en-US", "account.sign_in_incomplete_because", { reason }),
  );
  // A new security epoch shows the reason again, without reading it out.
  state.securityEpoch = "2";
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.ok(notice()?.textContent.includes(reason));
  assert.ok(!live.textContent.includes(reason));
  // Account settings says the same.
  await user.click(
    screen.getByRole("button", { name: /Account and application menu/ }),
  );
  await user.click(await screen.findByRole("menuitem", { name: "Settings" }));
  await user.click(screen.getByRole("link", { name: "Account" }));
  const section = await waitFor(() => {
    const element = document.getElementById("settings-account");
    assert.ok(element);
    return element;
  });
  assert.ok(section.textContent.includes(text("account.sign_in_incomplete")));
  assert.ok(section.textContent.includes(reason));
  assert.equal(app.calls.create, 0);
});

test("a failed sign-in of someone with their own model shows under the input until dismissed", async (ctx) => {
  const state = customModels();
  state.account.actions.login = true;
  const app = await renderApp(ctx, state);
  const notice = () => document.querySelector(".composer-sign-in-notice");
  assert.ok(notice() === null);
  Object.assign(
    state.account,
    ownSignIn(state.account, "5", "failed", "oauth_browser_open_failed"),
  );
  await app.publish();
  await waitFor(() =>
    assert.ok(
      notice()?.textContent.includes(
        translate("en-US", "account.error.browser"),
      ),
    ),
  );
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(
    within(notice()).getByRole("button", { name: "Dismiss this notice" }),
  );
  await waitFor(() => assert.ok(notice() === null));
  // The same failure in later snapshots stays dismissed.
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.ok(notice() === null);
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, { target: { value: "Use my model service" } });
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false);
});

test("Host preparation, failures and default selection are not first-use setup", () => {
  const state = signedOut();
  state.account.state = "checking";
  assert.deepEqual(classify(state), { reason: "checking", action: null });
  state.account.errorCode = "metask_service_unavailable";
  assert.deepEqual(classify(state), {
    reason: "unconfirmed",
    action: "confirm",
  });
  state.account.errorCode = "none";
  state.account.state = "authorizing";
  assert.deepEqual(classify(state), { reason: "authorizing", action: null });
  state.account.actions.cancel = true;
  assert.deepEqual(classify(state), {
    reason: "authorizing",
    action: "cancel",
  });
  state.account.state = "authenticated";
  state.models.providers[0].catalogState = "loading";
  assert.deepEqual(classify(state), { reason: "loading", action: null });
  state.models.providers[0].catalogState = "failed";
  assert.deepEqual(classify(state), {
    reason: "catalog_failed",
    action: "refresh",
  });
  state.models.providers[0].errorCode = "account_suspended";
  assert.deepEqual(classify(state), {
    reason: "account_suspended",
    action: null,
  });
  state.models.providers[0].errorCode = "no_models";
  assert.deepEqual(classify(state), { reason: "no_models", action: "refresh" });
  state.newTaskAdmission.reason = "shutting_down";
  assert.deepEqual(classify(state), { reason: "preparing", action: null });
  // The Models store holds Custom Providers only: a Metask flow goes on with
  // a note beside it, and only a Custom choice waits for the store.
  state.models.persistenceHealth = "recovery_required";
  assert.deepEqual(classify(state), { reason: "preparing", action: null });
  assert.deepEqual(
    classify(state, { selected: { sourceId: "custom", modelId: "model" } }),
    { reason: "persistence", action: "models" },
  );
  assert.deepEqual(customModelsUnavailableNotice(state.models), {
    reason: "custom_models_unavailable",
    action: "models",
  });
  state.models.persistenceHealth = "ready";
  assert.equal(customModelsUnavailableNotice(state.models), null);
  state.newTaskAdmission.reason = "none";
  state.account.state = "signed_out";
  assert.deepEqual(classify(state, { hasReadyModels: true }), {
    reason: "choose",
    action: "choose_model",
  });
  // A chosen model above the account's level is told apart from one gone.
  const signedIn = structuredClone(state);
  signedIn.account.state = "authenticated";
  Object.assign(signedIn.models.providers[0], {
    catalogState: "ready",
    errorCode: "none",
  });
  const selected = { sourceId: "metask", modelId: "model" };
  for (const [locked, reason] of [
    [true, "model_locked"],
    [false, "model_unavailable"],
  ])
    assert.deepEqual(
      classify(signedIn, { selected, locked, hasReadyModels: true }),
      { reason, action: "choose_model" },
    );
  state.models.availability = "loading";
  assert.deepEqual(classify(state), { reason: "loading", action: null });
});

test("first-use setup is dismissible, repeatable manually and remembered across remounts", async (ctx) => {
  const app = await renderApp(ctx, signedOut(), { strict: true });
  const dialog = await screen.findByRole("dialog", {
    name: "Get started with MetaWork",
  });
  assert.ok(
    within(dialog).getByRole("button", { name: "Configure your own models" }),
  );
  await waitFor(() =>
    assert.ok(
      document.activeElement ===
        within(dialog).getByRole("button", { name: "Sign in with Metask" }),
      "sign-in should receive initial focus",
    ),
  );
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(
    within(dialog).getByRole("button", { name: "Skip for now" }),
  );
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("dialog") === null,
      "setup dialog should be closed",
    ),
  );
  const textarea = document.querySelector(".composer-bar textarea");
  await waitFor(() =>
    assert.ok(
      document.activeElement === textarea,
      "focus should return to the Composer",
    ),
  );
  fireEvent.change(textarea, { target: { value: "Keep this task draft" } });
  fireEvent.keyDown(textarea, { key: "Enter" });
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, true);
  assert.match(
    document.querySelector(".composer-model-notice").textContent,
    /Sign in or configure/,
  );
  await app.publish();
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  await user.click(screen.getByRole("button", { name: "Get started" }));
  const reopened = await screen.findByRole("dialog");
  assert.ok(reopened);
  await user.keyboard("{Escape}");
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("dialog") === null,
      "setup dialog should be closed",
    ),
  );
  assert.equal(textarea.value, "Keep this task draft");
  assert.equal(hostSettings.modelSetupIntroduced, true);
  app.view.unmount();
  app.mount();
  await waitFor(() =>
    assert.match(
      document.querySelector(".composer-model-notice")?.textContent ?? "",
      /Sign in or configure/,
    ),
  );
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  assert.equal(
    document.querySelector(".composer-bar textarea").value,
    "Keep this task draft",
  );
  assert.deepEqual(app.calls, {
    login: 0,
    cancel: 0,
    refresh: 0,
    create: 0,
    input: 0,
    select: 0,
  });
});

test("login leaves setup, permits cancellation and never sends the preserved draft", async (ctx) => {
  const app = await renderApp(ctx);
  const user = userEvent.setup({ document: dom.window.document });
  let dialog = await screen.findByRole("dialog");
  await user.click(
    within(dialog).getByRole("button", { name: "Skip for now" }),
  );
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("dialog") === null,
      "setup dialog should be closed",
    ),
  );
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, { target: { value: "Do this after setup" } });
  await user.click(screen.getByRole("button", { name: "Get started" }));
  dialog = await screen.findByRole("dialog");
  await user.click(
    within(dialog).getByRole("button", { name: "Sign in with Metask" }),
  );
  await screen.findByRole("button", { name: "Cancel sign-in" });
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  assert.equal(app.calls.login, 1);
  assert.equal(textarea.value, "Do this after setup");
  await user.click(screen.getByRole("button", { name: "Cancel sign-in" }));
  await screen.findByRole("button", { name: "Get started" });
  assert.equal(app.calls.cancel, 1);
  app.snapshot.account = structuredClone(fixture.account);
  app.snapshot.models = structuredClone(fixture.models);
  app.snapshot.newTaskAdmission = structuredClone(fixture.newTaskAdmission);
  await app.publish();
  await waitFor(() =>
    assert.ok(!document.querySelector(".composer-model-notice")),
  );
  assert.equal(textarea.value, "Do this after setup");
  assert.equal(app.calls.create, 0);
  assert.equal(app.calls.input, 0);
});

test("configure opens Models for user-added model management and preserves the draft", async (ctx) => {
  const app = await renderApp(ctx);
  const user = userEvent.setup({ document: dom.window.document });
  let dialog = await screen.findByRole("dialog");
  await user.click(
    within(dialog).getByRole("button", { name: "Skip for now" }),
  );
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, {
    target: { value: "Preserve my configuration task" },
  });
  await user.click(await screen.findByRole("button", { name: "Get started" }));
  dialog = await screen.findByRole("dialog");
  await user.click(
    within(dialog).getByRole("button", { name: "Configure your own models" }),
  );
  await screen.findByRole("heading", { name: "Custom models" });
  await waitFor(() =>
    assert.ok(
      screen.queryByRole("dialog", { name: "Get started with MetaWork" }) ===
        null,
      "setup dialog should be closed",
    ),
  );
  assert.equal(screen.queryByRole("link", { name: "Providers" }), null);
  assert.equal(screen.queryByRole("combobox", { name: "Default model" }), null);
  await screen.findByRole("heading", { name: "Models" });
  await user.click(screen.getByRole("button", { name: "Back to main view" }));
  await waitFor(() =>
    assert.ok(
      document.activeElement === textarea,
      "focus returns to the draft",
    ),
  );
  assert.equal(textarea.value, "Preserve my configuration task");
  assert.equal(app.calls.login, 0);
  assert.equal(app.calls.select, 0);
  assert.equal(app.calls.refresh, 0);
});

for (const capability of [
  "customProviderManagement",
  "customProviderSecretCapture",
  "customModelTest",
])
  test(`setup hides custom configuration without ${capability}`, async (ctx) => {
    const state = signedOut();
    state.capabilities[capability] = false;
    await renderApp(ctx, state);
    const dialog = await screen.findByRole("dialog");
    assert.equal(
      within(dialog).queryByRole("button", {
        name: "Configure your own models",
      }),
      null,
    );
    assert.match(dialog.textContent, /Sign in with Metask to choose a model/);
  });

test("checking and catalog failures never open onboarding or pretend that identity was lost", async (ctx) => {
  const state = signedOut();
  state.account.state = "checking";
  const app = await renderApp(ctx, state);
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  state.account = structuredClone(fixture.account);
  state.models.availability = "failed";
  state.models.providers[0].catalogState = "failed";
  await app.publish();
  const retry = await screen.findByRole("button", {
    name: "Retry",
    exact: true,
  });
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  fireEvent.click(retry);
  await waitFor(() => assert.equal(app.calls.refresh, 1));
  assert.equal(app.calls.login, 0);
});

test("existing configuration marks onboarding handled before it later becomes unavailable", async (ctx) => {
  const state = structuredClone(fixture);
  state.tasks = [];
  const app = await renderApp(ctx, state);
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  const next = signedOut();
  state.account = next.account;
  state.models = next.models;
  state.newTaskAdmission = next.newTaskAdmission;
  await app.publish();
  await screen.findByRole("button", { name: "Get started" });
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
});

test("a retained draft defers automatic onboarding and remains editable", async (ctx) => {
  // Account checking must not interrupt a user who has already begun writing.
  const state = signedOut();
  state.account.state = "checking";
  const app = await renderApp(ctx, state);
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, {
    target: { value: "Writing while the account is checked" },
  });
  state.account.state = "signed_out";
  await app.publish();
  await screen.findByRole("button", { name: "Get started" });
  assert.ok(
    screen.queryByRole("dialog") === null,
    "setup dialog should be closed",
  );
  assert.equal(textarea.value, "Writing while the account is checked");
});

test("signed-out users with a ready custom model can send without seeing setup", async (ctx) => {
  const state = customModels();
  const app = await renderApp(ctx, state);
  assert.ok(
    !screen.queryByRole("dialog", { name: "Get started with MetaWork" }),
  );
  assert.ok(!document.querySelector(".composer-model-notice"));
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, { target: { value: "Use my model service" } });
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false);
  assert.equal(app.calls.login, 0);
  assert.equal(app.calls.select, 0);
});

test("an available model is selected in the task input rather than model management", async (ctx) => {
  const state = customModels();
  state.models.defaultSelection = null;
  const app = await renderApp(ctx, state);
  const user = userEvent.setup({ document: dom.window.document });
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.change(textarea, {
    target: { value: "Keep this draft while choosing" },
  });
  await user.click(
    screen.getByRole("button", { name: "Choose a model", exact: true }),
  );
  const option = await screen.findByRole("option", { name: /Fixture model/ });
  await user.click(option);
  assert.equal(textarea.value, "Keep this draft while choosing");
  assert.equal(screen.getByRole("button", { name: "Send" }).disabled, false);
  assert.equal(screen.queryByRole("dialog", { name: "Settings" }), null);
  assert.equal(app.calls.select, 0);
  assert.equal(app.calls.create, 0);
});

test("model credential recovery opens Models and has no retired Provider entry", () => {
  const state = customModels();
  state.models.defaultSelection = null;
  state.models.customProviders[0].models = [];
  state.models.customProviders[0].state = "configuring";
  state.models.customProviders[0].credentialStatus = "missing";
  state.newTaskAdmission.available = false;
  for (const accountState of ["checking", "signed_out", "authenticated"]) {
    state.account.state = accountState;
    assert.deepEqual(classify(state), {
      reason: "provider_unavailable",
      action: "models",
    });
  }
  assert.deepEqual(classify(state, { customProvidersAvailable: false }), {
    reason: "provider_unavailable",
    action: null,
  });
});

test("active IME composition is not interrupted by delayed startup checks", async (ctx) => {
  const state = signedOut();
  state.account.state = "checking";
  const app = await renderApp(ctx, state);
  const textarea = document.querySelector(".composer-bar textarea");
  fireEvent.compositionStart(textarea);
  state.account.state = "signed_out";
  await app.publish();
  await screen.findByRole("button", { name: "Get started" });
  assert.ok(!screen.queryByRole("dialog"));
  fireEvent.change(textarea, { target: { value: "正在输入" } });
  fireEvent.compositionEnd(textarea);
  assert.ok(!screen.queryByRole("dialog"));
  assert.equal(textarea.value, "正在输入");
});

test("an open Task can switch to a newly added source without creating a Task", async (ctx) => {
  const state = structuredClone(fixture);
  const [task] = state.tasks;
  task.title = "Saved work";
  task.modelIntent = {
    modelRef: state.models.defaultSelection,
    selectionRevision: "7",
    state: "committed",
  };
  const app = await renderApp(ctx, state);
  const user = userEvent.setup({ document });
  await user.click(
    (await screen.findAllByRole("button", { name: /Saved work/ }))[0],
  );
  await screen.findByRole("button", { name: "Task information", exact: true });

  // A separate connection can offer the same model ID as Metask.
  const [source] = customModels().models.customProviders;
  source.models[0].displayName = "Added model";
  state.models.customProviders.push(source);
  await app.publish();
  const trigger = screen.getByRole("combobox", { name: "Model" });
  assert.match(trigger.textContent, /Fixture model/);
  await user.click(trigger);
  const added = await screen.findByRole("option", { name: /Added model/ });
  assert.ok(screen.getByRole("option", { name: /Fixture model/ }));
  assert.equal(app.calls.select, 0);

  const select = ctx.mock.method(
    TaskRequests.prototype,
    "selectModel",
    async (taskId, _, modelRef) => {
      task.modelIntent = {
        modelRef,
        selectionRevision: "8",
        state: "committed",
      };
      state.revision = String(BigInt(state.revision) + 1n);
      return { accepted: true, taskId, selectionRevision: "8", reason: null };
    },
  );
  await user.click(added);
  await waitFor(() => assert.match(trigger.textContent, /Added model/));
  assert.deepEqual(
    select.mock.calls.map((call) => call.arguments),
    [
      [
        task.id,
        "7",
        { sourceId: source.id, modelId: source.models[0].id },
        source.sourceGeneration,
        source.catalogGeneration,
      ],
    ],
  );
  assert.equal(app.calls.create, 0);
  assert.equal(app.calls.input, 0);
});

test("an existing Task stays selected when model authorization becomes unavailable", async (ctx) => {
  const state = signedOut();
  state.account.state = "checking";
  state.tasks = [structuredClone(fixture.tasks[0])];
  state.tasks[0].title = "Saved work";
  const app = await renderApp(ctx, state);
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(
    (await screen.findAllByRole("button", { name: /Saved work/ }))[0],
  );
  await screen.findByRole("button", { name: "Task information", exact: true });
  state.account.state = "signed_out";
  await app.publish();
  await waitFor(() =>
    assert.ok(!document.querySelector(".composer-model-notice")),
  );
  assert.ok(
    !screen.queryByRole("dialog", { name: "Get started with MetaWork" }),
  );
  assert.ok(
    screen.getByRole("button", { name: "Task information", exact: true }),
  );
  assert.equal(app.calls.create, 0);
});

test("a setting the Host cannot record still suppresses repeat setup in this session", async (ctx) => {
  settingsAccepted = false;
  ctx.mock.method(window.Storage.prototype, "getItem", () => {
    throw new Error("Storage unavailable");
  });
  ctx.mock.method(window.Storage.prototype, "setItem", () => {
    throw new Error("Storage unavailable");
  });
  const app = await renderApp(ctx);
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(
    within(await screen.findByRole("dialog")).getByRole("button", {
      name: "Skip for now",
    }),
  );
  await waitFor(() => assert.ok(!screen.queryByRole("dialog")));
  assert.deepEqual(settingsUpdates, [{ modelSetupIntroduced: true }]);
  assert.equal(hostSettings.modelSetupIntroduced, false);
  await app.publish();
  assert.ok(!screen.queryByRole("dialog"));
  assert.ok(screen.getByRole("button", { name: "Get started" }));
});

test("Chinese setup and the persistent hint remain actionable", async (ctx) => {
  await renderApp(ctx, signedOut(), { locale: "zh-CN" });
  const user = userEvent.setup({ document: dom.window.document });
  const dialog = await screen.findByRole("dialog", {
    name: "开始使用 MetaWork",
  });
  assert.ok(within(dialog).getByRole("button", { name: "配置自己的模型" }));
  await user.click(within(dialog).getByRole("button", { name: "暂时跳过" }));
  await screen.findByRole("button", { name: "开始使用", exact: true });
  assert.match(
    document.querySelector(".composer-model-notice").textContent,
    /登录或配置模型后即可发送/,
  );
});

test("a retained Metask choice can reopen alternative setup without changing its source", async (ctx) => {
  hostSettings.modelSetupIntroduced = true;
  const state = signedOut();
  state.models.defaultSelection = structuredClone(
    fixture.models.defaultSelection,
  );
  const original = structuredClone(state.models.defaultSelection);
  const app = await renderApp(ctx, state);
  const user = userEvent.setup({ document: dom.window.document });
  assert.match(
    document.querySelector(".composer-model-notice").textContent,
    /Sign in with Metask to use this model/,
  );
  await user.click(screen.getByRole("button", { name: "Other options" }));
  const dialog = await screen.findByRole("dialog", {
    name: "Get started with MetaWork",
  });
  await user.click(
    within(dialog).getByRole("button", { name: "Configure your own models" }),
  );
  await screen.findByRole("heading", { name: "Custom models" });
  assert.deepEqual(state.models.defaultSelection, original);
  assert.equal(app.calls.select, 0);
  assert.equal(app.calls.login, 0);
});

test("a ready alternative does not immediately close manually opened setup", async (ctx) => {
  const state = customModels();
  state.models.defaultSelection = structuredClone(
    fixture.models.defaultSelection,
  );
  Object.assign(state.newTaskAdmission, { available: true, reason: "none" });
  const app = await renderApp(ctx, state);
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(screen.getByRole("button", { name: "Other options" }));
  // Observe the settled controlled state, not the first portal render before
  // App's readiness effect gets a chance to run.
  await act(
    async () => new Promise((resolve) => requestAnimationFrame(resolve)),
  );
  const dialog = await screen.findByRole("dialog", {
    name: "Get started with MetaWork",
  });
  assert.ok(
    !dialog.hasAttribute("data-ending-style"),
    "manual setup must remain open",
  );
  await user.click(
    within(dialog).getByRole("button", { name: "Configure your own models" }),
  );
  await screen.findByRole("heading", { name: "Custom models" });
  assert.equal(app.calls.login, 0);
  assert.equal(app.calls.select, 0);
});

test("a saved service with no tested model goes directly to Models", () => {
  const state = customModels();
  state.models.defaultSelection = null;
  state.models.customProviders[0].models = [];
  state.models.customProviders[0].state = "configuring";
  state.newTaskAdmission.available = false;
  assert.deepEqual(classify(state), {
    reason: "provider_unavailable",
    action: "models",
  });
});

test("an unconfirmed login offers one retry that waits out the attempt underway", async (ctx) => {
  hostSettings.modelSetupIntroduced = true;
  const state = signedOut();
  Object.assign(state.account, {
    state: "checking",
    errorCode: "metask_service_unavailable",
    actions: { ...state.account.actions, retry: true, logout: true },
  });
  state.models.defaultSelection = structuredClone(
    fixture.models.defaultSelection,
  );
  let retries = 0;
  ctx.mock.method(AccountRequests.prototype, "retryRefresh", async () => {
    retries++;
    state.account.actions.retry = false;
    state.revision = String(BigInt(state.revision) + 1n);
    return { accepted: true, errorCode: "none", attemptId: "retry-1" };
  });
  await renderApp(ctx, state);
  const user = userEvent.setup({ document: dom.window.document });
  assert.match(
    document.querySelector(".composer-model-notice").textContent,
    /Can't confirm your sign-in yet\. Your text is kept\./,
  );
  await user.click(screen.getByRole("button", { name: "Try again now" }));
  await waitFor(() =>
    assert.equal(
      screen.getByRole("button", { name: "Try again now" }).disabled,
      true,
    ),
  );
  assert.equal(retries, 1);
});

test("generic workspace admission does not masquerade as a model failure", () => {
  const state = signedOut();
  state.newTaskAdmission = {
    available: false,
    reason: "workspace_unavailable",
    metask: "none",
  };
  assert.deepEqual(classify(state), { reason: "required", action: "start" });
  state.newTaskAdmission.reason = "shutting_down";
  assert.deepEqual(classify(state), { reason: "preparing", action: null });
});

test("a Metask connection holds back only Metask models, without a false action", () => {
  const state = structuredClone(fixture);
  const metask = { sourceId: "metask", modelId: "model" };
  for (const reason of ["recovering", "unreachable"]) {
    state.newTaskAdmission.metask = reason;
    assert.deepEqual(classify(state, { selected: metask, valid: true }), {
      reason,
      action: null,
    });
    assert.equal(
      classify(state, {
        selected: { sourceId: "custom-1", modelId: "model" },
        valid: true,
      }),
      null,
    );
  }
  state.newTaskAdmission.metask = "none";
  assert.equal(classify(state, { selected: metask, valid: true }), null);
});

test("schedule persistence recovery opens its existing page without starting model setup", async (ctx) => {
  const state = signedOut();
  state.capabilities.scheduledTaskPersistenceHealth = "write_failed";
  state.capabilities.scheduledTaskRecoveryAvailable = true;
  const app = await renderApp(ctx, state);
  const user = userEvent.setup({ document: dom.window.document });
  assert.ok(
    !screen.queryByRole("dialog", { name: "Get started with MetaWork" }),
  );
  await user.click(screen.getByRole("button", { name: "Scheduled tasks" }));
  await screen.findByRole("heading", { name: "Scheduled tasks" });
  assert.ok(screen.getByRole("button", { name: "Start with a clean store" }));
  assert.equal(app.calls.login, 0);
  assert.equal(app.calls.select, 0);
  assert.equal(app.calls.create, 0);
});

test("an accepted model reset remains accepted when its own refresh advances security", async (ctx) => {
  hostSettings.modelSetupIntroduced = true;
  const state = customModels();
  state.models.persistenceHealth = "recovery_required";
  let calls = 0;
  ctx.mock.method(ModelRequests.prototype, "resetStore", async () => {
    calls++;
    state.securityEpoch = "2";
    state.revision = String(BigInt(state.revision) + 1n);
    return { accepted: true, errorCode: "none" };
  });
  await renderApp(ctx, state);
  const user = userEvent.setup({ document });
  await user.click(
    screen.getByRole("button", {
      name: "Sign in · Account and application menu",
    }),
  );
  await user.click(
    await screen.findByRole("menuitem", { name: "Settings", exact: true }),
  );
  await user.click(screen.getByRole("link", { name: "Models", exact: true }));
  await user.click(
    screen.getByRole("button", {
      name: translate("en-US", "settings.models_reset_action"),
      exact: true,
    }),
  );
  await user.click(
    screen.getByRole("button", {
      name: translate("en-US", "settings.models_reset_confirm"),
      exact: true,
    }),
  );
  await waitFor(() => assert.equal(calls, 1));
  await waitFor(() => assert.ok(screen.queryByRole("alertdialog") === null));
  assert.ok(
    !document.body.textContent.includes(
      translate("en-US", "settings.models_reset_failed"),
    ),
  );
  assert.equal(
    screen.getByRole("button", {
      name: translate("en-US", "settings.models_reset_action"),
      exact: true,
    }).disabled,
    false,
  );
});
