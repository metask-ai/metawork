import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { decodeAppSnapshot } from "../frontend/src/contracts/decode-contracts.ts";

// The Settings page as the App opens it (app/settings/Settings.tsx): each
// feature's section with the wiring it took over from the App, under a
// HostProvider whose connection never talks to a Host. The views themselves
// are covered by account-panel, account-menu, composer-controls,
// global-instructions-settings and the whole-App suites.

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
  Event: dom.window.Event,
  HTMLElement: dom.window.HTMLElement,
  HTMLInputElement: dom.window.HTMLInputElement,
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

const { act, cleanup, fireEvent, render, renderHook, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { Settings } = await vite.ssrLoadModule("/src/app/settings/Settings.tsx");
const { useAccountCommands } = await vite.ssrLoadModule(
  "/src/features/account/hooks.ts",
);
const { useModelConfiguration } = await vite.ssrLoadModule(
  "/src/features/models/hooks.ts",
);
const { useAutomaticWorkspaceRootCommands } = await vite.ssrLoadModule(
  "/src/features/workspaces/hooks.ts",
);
const { useGlobalInstructions } = await vite.ssrLoadModule(
  "/src/features/instructions/hooks.ts",
);
const { GlobalInstructionsSettings } = await vite.ssrLoadModule(
  "/src/features/instructions/GlobalInstructionsSettings.tsx",
);
const { TaskListProvider, useTaskList } = await vite.ssrLoadModule(
  "/src/features/tasks/hooks/task-list.ts",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { attentionStatus, observeFeedback } = await vite.ssrLoadModule(
  "/src/stores/feedback-state.ts",
);
const { feedbackWriter } = await vite.ssrLoadModule(
  "/src/stores/feedback-writer.ts",
);
const { snapshotWriter } = await vite.ssrLoadModule(
  "/src/stores/snapshot-writer.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const { newTasksNotSharedReasons } = await vite.ssrLoadModule(
  "/src/contracts/contracts.ts",
);

const fixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
);

test.beforeEach(() => {
  snapshotWriter.clear();
  feedbackWriter.clear();
});
test.afterEach(() => {
  cleanup();
  snapshotWriter.clear();
  feedbackWriter.clear();
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const text = (id, values) => translate("en-US", id, values);
/** Whether `words` show anywhere on the page. */
const shown = (words) => document.body.textContent.includes(words);

/** What the Host says of the shared folder, the one of its sayings that is
 * `wanted`, as the decoder of the real connection reads it. */
function toldByHost(wanted) {
  const read = (name) =>
    JSON.parse(
      readFileSync(
        new URL(
          `../frontend/src/contracts/__fixtures__/${name}.fixture`,
          import.meta.url,
        ),
        "utf8",
      ),
    );
  const view = read("product-view");
  Object.assign(view.context, read("shared-folder").find(wanted));
  const { newTasksShared, newTasksNotShared } = decodeAppSnapshot(view);
  return {
    ...(newTasksShared && { newTasksShared }),
    ...(newTasksNotShared && { newTasksNotShared }),
  };
}

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

/** The feedback port, wired to the feedback store as app/provider.tsx does. */
const feedbackPort = {
  begin(source, audience) {
    const token = feedbackWriter.begin(source, audience);
    return (status, securityEpoch) =>
      feedbackWriter.settle(token, status, securityEpoch);
  },
};

const modelRequests = [
  "refreshCatalog",
  "createCustomProvider",
  "createBuiltinProvider",
  "removeCustomModel",
  "testCustomModel",
  "updateCustomProvider",
  "replaceCustomProviderCredential",
  "replaceCustomModel",
];
const accountRequests = [
  "beginLogin",
  "cancelOperation",
  "retryRefresh",
  "refreshSummary",
  "openRecharge",
  "openAccountPage",
  "openMembership",
  "logout",
];

/**
 * A HostProvider whose AppConnection never talks to a Host: the test raises
 * its callbacks and answers each request and each wait for a committed
 * view. `start` renders under it; the session then begins ready in
 * generation "1", security epoch "1".
 */
function hostHarness(ctx) {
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
  const request =
    (name) =>
    (...values) => {
      const reply = deferred();
      sent.push({ name, values, reply });
      return reply.promise;
    };
  const client = {
    workspaces: {
      chooseAutomaticRoot: request("workspaces.chooseAutomaticRoot"),
      resetAutomaticRoot: request("workspaces.resetAutomaticRoot"),
      retryAutomaticRoot: request("workspaces.retryAutomaticRoot"),
    },
    instructions: {
      readGlobal: request("instructions.readGlobal"),
      saveGlobal: request("instructions.saveGlobal"),
    },
    models: Object.fromEntries(
      modelRequests.map((name) => [name, request(`models.${name}`)]),
    ),
    account: Object.fromEntries(
      accountRequests.map((name) => [name, request(`account.${name}`)]),
    ),
  };
  const wrapper = ({ children }) =>
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(HostProvider, { client, feedback: feedbackPort }, children),
    );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  return {
    raise,
    refreshes,
    sent,
    /** The requests sent so far named `name`. */
    named: (name) => sent.filter((entry) => entry.name === name),
    async start(renderUnder) {
      const view = renderUnder(wrapper);
      await raise("onGeneration", "1");
      await raise("onSecurityInvalidated", "1", "1");
      await raise("onReady", true);
      return view;
    },
  };
}

const readyRoot = {
  generation: "5",
  mode: "custom",
  canonicalRoot: "/work/Automatic",
  health: "ready",
  redacted: false,
  canChoose: true,
  canReset: true,
  canRetry: false,
};

function archivedTask(id, title) {
  return {
    id,
    signal: "none",
    recentOrder: id === "t1" ? "2" : "1",
    title,
    workspaceId: null,
    projectId: null,
    archived: true,
    lifecycle: "idle",
    deletionStatus: "none",
    permissionReviewState: "none",
    currentRunPhase: null,
    activeOperation: null,
    unreadCompletionRunId: null,
    archiveBlocker: null,
    deleteBlocker: null,
    pinned: false,
    historyReadOnly: false,
    activeCompactPhase: null,
    lastCompactPhase: null,
    latestTerminal: null,
  };
}

/** A snapshot as the App renders it, with `patch` over the fixture's. */
function snapshotWith(patch = {}) {
  return {
    ...fixture,
    revision: "41",
    taskIndex: [],
    automaticWorkspaceRoot: readyRoot,
    capabilities: {
      ...fixture.capabilities,
      customProviderManagement: true,
      customProviderSecretCapture: true,
      customModelTest: true,
    },
    ...patch,
  };
}

/**
 * The App's part: the one instance of the account's and the models'
 * commands and the T4 row, handed to the Settings page as App.tsx hands
 * them, and the Task list's, provided above the page as App.tsx provides
 * it. `held.models` is the models' instance, for a command another view
 * starts; `held.onShareNewTasks` and `held.settingsReadFailed` stand in for
 * the App's.
 */
function AppSettings({ snapshot, held = {} }) {
  const account = useAccountCommands(feedbackWriter);
  const modelConfiguration = useModelConfiguration(feedbackWriter, {
    current: "1",
  });
  held.models = modelConfiguration;
  const taskList = useTaskList({
    snapshot,
    snapshotLoaded: true,
    feedback: feedbackWriter,
    generationNow: { current: "1" },
    openTask() {},
  });
  return createElement(
    TaskListProvider,
    { value: taskList },
    createElement(Settings, {
      snapshot,
      focusTarget: "title",
      onBack() {},
      legacyImport: null,
      automaticErrorReports: { enabled: false, set() {} },
      settingsReadFailed: held.settingsReadFailed ?? false,
      onShareNewTasks: held.onShareNewTasks ?? (async () => true),
      account,
      modelConfiguration,
      updates: { status: null, pending: null, refused: null, act() {} },
      webLink: { failedLabel: "Could not open", onOpen: async () => false },
      onOpenExternalLink: async () => false,
    }),
  );
}

async function renderSettings(ctx, patch, held) {
  const host = hostHarness(ctx);
  const view = await host.start((wrapper) =>
    render(
      createElement(AppSettings, { snapshot: snapshotWith(patch), held }),
      { wrapper },
    ),
  );
  return {
    ...host,
    rerender: (next) =>
      view.rerender(
        createElement(AppSettings, { snapshot: snapshotWith(next), held }),
      ),
  };
}

function openSection(id) {
  fireEvent.click(screen.getByRole("link", { name: text(id) }));
}

test("an automatic workspace root change the Host applied awaits the committed view; a cancelled choice does not", async (ctx) => {
  const app = await renderSettings(ctx);
  fireEvent.click(
    screen.getByRole("button", {
      name: text("settings.automatic_workspace.choose"),
    }),
  );
  assert.deepEqual(app.named("workspaces.chooseAutomaticRoot")[0].values, [
    "5",
  ]);
  await act(async () =>
    app
      .named("workspaces.chooseAutomaticRoot")[0]
      .reply.resolve({ outcome: "cancelled" }),
  );
  assert.equal(app.refreshes.length, 0);
  const reset = screen.getByRole("button", {
    name: text("settings.automatic_workspace.reset"),
  });
  assert.equal(reset.disabled, false);

  fireEvent.click(reset);
  assert.deepEqual(app.named("workspaces.resetAutomaticRoot")[0].values, ["5"]);
  await act(async () =>
    app
      .named("workspaces.resetAutomaticRoot")[0]
      .reply.resolve({ outcome: "applied" }),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(shown(text("settings.automatic_workspace.resetting")), true);
  // The snapshot that shows the change ends what the row asked for.
  await act(async () => app.refreshes[0].resolve());
  app.rerender({ automaticWorkspaceRoot: { ...readyRoot, generation: "6" } });
  await waitFor(() =>
    assert.equal(shown(text("settings.automatic_workspace.resetting")), false),
  );
});

test("a failed automatic workspace root command awaits the committed view, then shows that it failed", async (ctx) => {
  const app = await renderSettings(ctx);
  fireEvent.click(
    screen.getByRole("button", {
      name: text("settings.automatic_workspace.choose"),
    }),
  );
  await act(async () =>
    app
      .named("workspaces.chooseAutomaticRoot")[0]
      .reply.reject(new Error("lost")),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(
    shown(text("settings.automatic_workspace.command_failed")),
    false,
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(
    shown(text("settings.automatic_workspace.command_failed")),
    true,
  );
});

test("an automatic workspace root command is not sent while the session is unavailable", async (ctx) => {
  const host = hostHarness(ctx);
  const { result } = await host.start((wrapper) =>
    renderHook(() => useAutomaticWorkspaceRootCommands(), { wrapper }),
  );
  await host.raise("onReady", false);
  let outcome;
  const asked = result.current.choose("5").then((value) => {
    outcome = value;
  });
  await act(async () => {});
  assert.equal(host.sent.length, 0);
  // Not sent, it answers at once.
  await act(async () => asked);
  assert.equal(outcome, false);
  assert.equal(host.refreshes.length, 0);
});

// The row's command, its failure and an answer it waits for belong to
// the connection generation it was asked in.

async function newGeneration(app) {
  await app.raise("onGeneration", "2");
  await app.raise("onSecurityInvalidated", "2", "2");
  await app.raise("onReady", true);
}

const automaticRootButton = (id) =>
  screen.getByRole("button", {
    name: text(`settings.automatic_workspace.${id}`),
  });

test("an automatic workspace root failure answered in a newer generation shows nothing and reads no view", async (ctx) => {
  const app = await renderSettings(ctx);
  fireEvent.click(automaticRootButton("choose"));
  assert.equal(automaticRootButton("choosing").disabled, true);
  await newGeneration(app);
  // The new generation has nothing of the old one in flight.
  assert.equal(automaticRootButton("choose").disabled, false);
  const elsewhere = automaticRootButton("reset");
  elsewhere.focus();
  await act(async () =>
    app
      .named("workspaces.chooseAutomaticRoot")[0]
      .reply.reject(new Error("the old connection ended")),
  );
  await act(() => new Promise((resolve) => requestAnimationFrame(resolve)));
  // Nothing of it moves focus either.
  assert.equal(document.activeElement === elsewhere, true);
  assert.equal(app.refreshes.length, 0);
  assert.equal(
    shown(text("settings.automatic_workspace.command_failed")),
    false,
  );
  assert.equal(automaticRootButton("choose").disabled, false);
});

test("an automatic workspace root change applied in a newer generation reads no view", async (ctx) => {
  const app = await renderSettings(ctx);
  fireEvent.click(automaticRootButton("reset"));
  await newGeneration(app);
  assert.equal(automaticRootButton("reset").disabled, false);
  await act(async () =>
    app
      .named("workspaces.resetAutomaticRoot")[0]
      .reply.resolve({ outcome: "applied" }),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(shown(text("settings.automatic_workspace.resetting")), false);
});

test("a new generation shows no automatic workspace root failure of an older one", async (ctx) => {
  const app = await renderSettings(ctx);
  fireEvent.click(automaticRootButton("choose"));
  await act(async () =>
    app
      .named("workspaces.chooseAutomaticRoot")[0]
      .reply.reject(new Error("lost")),
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(
    shown(text("settings.automatic_workspace.command_failed")),
    true,
  );
  await newGeneration(app);
  assert.equal(
    shown(text("settings.automatic_workspace.command_failed")),
    false,
  );
  // Asked again in the new generation, the row is its own.
  fireEvent.click(automaticRootButton("choose"));
  assert.equal(app.named("workspaces.chooseAutomaticRoot").length, 2);
  assert.equal(automaticRootButton("choosing").disabled, true);
});

test("an automatic workspace root command stays in flight while another section shows", async (ctx) => {
  const app = await renderSettings(ctx);
  fireEvent.click(
    screen.getByRole("button", {
      name: text("settings.automatic_workspace.choose"),
    }),
  );
  openSection("settings.account");
  openSection("settings.general");
  const choosing = screen.getByRole("button", {
    name: text("settings.automatic_workspace.choosing"),
  });
  assert.equal(choosing.disabled, true);
  assert.equal(app.named("workspaces.chooseAutomaticRoot").length, 1);
  await act(async () =>
    app
      .named("workspaces.chooseAutomaticRoot")[0]
      .reply.resolve({ outcome: "cancelled" }),
  );
  assert.equal(
    screen.getByRole("button", {
      name: text("settings.automatic_workspace.choose"),
    }).disabled,
    false,
  );
});

test("General groups session sharing separately and keeps the sharing state visible with details closed", async (ctx) => {
  const group = text("settings.session_sharing");
  const title = text("settings.share_new_tasks.title");
  const summary = text("settings.shared_folder.summary");
  const help = text("settings.shared_folder.help");
  const place = "/home/u/.metask/sessions";
  const elsewhere = text("settings.new_tasks_not_shared.title");
  const unusable = text("settings.shared_folder.unusable");
  /** The one row, and whether its switch is on. */
  const row = () => {
    const element = screen.getByText(title).closest(".settings-row");
    const toggle = within(element).getByRole("switch", { name: title });
    return { element, on: toggle.getAttribute("aria-checked") === "true" };
  };
  const states = () =>
    [elsewhere, unusable].filter((words) => screen.queryByText(words) !== null);
  const app = await renderSettings(ctx);
  assert.equal(screen.queryByText(title), null);
  assert.equal(screen.queryByText(group), null);
  app.rerender(toldByHost(({ newTasksShared }) => newTasksShared?.path));
  assert.deepEqual(
    screen.getAllByRole("heading", { level: 3 }).map((h) => h.textContent),
    [
      text("settings.general_basics"),
      group,
      text("settings.privacy_diagnostics"),
    ],
  );
  const sharing = within(screen.getByRole("region", { name: group }));
  sharing.getByRole("switch", { name: title, description: summary });
  const disclosure = sharing.getByText(
    text("settings.share_new_tasks.details"),
  );
  const details = disclosure.closest("details");
  assert.equal(details.open, false);
  assert.equal(sharing.queryByText(place), null);
  assert.equal(sharing.queryByText(help), null);
  for (const [locale, warning] of [
    ["en-US", /keys.*plain text/],
    ["zh-CN", /密钥.*原样/],
  ])
    assert.match(translate(locale, "settings.shared_folder.summary"), warning);
  assert.equal(row().on, true);
  assert.deepEqual(states(), []);
  fireEvent.click(disclosure);
  await within(details).findByText(place);
  assert.equal(details.open, true);
  // What is started in MetaCodes is not in MetaWork yet, and it is said.
  within(details).getByText(help);
  assert.match(help, /start in MetaCodes do not show/);
  // Without a path to show the rest is told all the same.
  app.rerender(
    toldByHost(({ newTasksShared }) => newTasksShared?.path === null),
  );
  assert.equal(row().element.querySelector("code"), null);
  within(details).getByText(help);
  fireEvent.click(disclosure);
  await waitFor(() => assert.ok(!sharing.queryByText(help)));
  for (const reason of newTasksNotSharedReasons) {
    // As the Host writes it and the connection reads it.
    const told = toldByHost(
      ({ newTasksNotShared }) =>
        newTasksNotShared?.reason === reason && newTasksNotShared.path !== null,
    );
    app.rerender(told);
    const off = reason === "turned_off";
    assert.equal(row().on, !off);
    const status = reason.startsWith("metacodes_") ? elsewhere : unusable;
    assert.deepEqual(states(), off ? [] : [status]);
    const why = text(`settings.new_tasks_not_shared.${reason}`);
    sharing.getByRole("switch", {
      name: title,
      description: off ? why : status,
    });
    assert.equal(sharing.queryByText(summary), null);
    assert.equal(sharing.queryByText(place), null);
    fireEvent.click(disclosure);
    await within(details).findByText(place);
    if (!off) within(details).getByText(why);
    within(details).getByText(
      text(`settings.new_tasks_not_shared.${reason}_help`),
    );
    assert.equal(sharing.queryByRole("button"), null);
    fireEvent.click(disclosure);
    await waitFor(() => assert.ok(!sharing.queryByText(place)));
  }
  // Nobody knows yet whether it can be used, and a folder on a share never is:
  // nothing is promised of the next Tasks.
  for (const reason of ["confirming", "unconfirmed"])
    for (const [locale, promise] of [
      ["en-US", /are shared\b/],
      ["zh-CN", /会共享/],
    ])
      assert.doesNotMatch(
        translate(locale, `settings.new_tasks_not_shared.${reason}_help`),
        promise,
      );
  // Turned off, the Tasks shared already are said to stay so.
  assert.match(
    text("settings.new_tasks_not_shared.turned_off"),
    /shared already stay shared/,
  );
  // With the folder out of use there is no place to name, and none is promised.
  app.rerender({ newTasksNotShared: { reason: "turned_off", path: null } });
  assert.equal(row().on, false);
  sharing.getByText(text("settings.new_tasks_not_shared.turned_off"));
  fireEvent.click(disclosure);
  await within(details).findByText(
    text("settings.new_tasks_not_shared.turned_off_help"),
  );
  assert.equal(details.querySelector("code"), null);
  for (const locale of ["en-US", "zh-CN"])
    assert.doesNotMatch(
      translate(locale, "settings.new_tasks_not_shared.turned_off"),
      /[:：]$/,
    );
  app.rerender({
    newTasksNotShared: { reason: "metacodes_fell_back", path: null },
  });
  assert.equal(row().element.querySelector("code"), null);
  app.rerender({});
  assert.equal(screen.queryByText(title), null);
  assert.equal(screen.queryByText(group), null);
});

test("whether new Tasks are shared is the Host's to record, and the row says so when it could not", async (ctx) => {
  const toggle = () =>
    screen.getByRole("switch", {
      name: text("settings.share_new_tasks.title"),
    });
  const failure = text("settings.share_new_tasks.not_saved");
  const disabled = () => toggle().getAttribute("aria-disabled") === "true";
  const newTasksShared = { path: "/home/u/.metask/sessions" };
  const asked = [];
  const held = {
    onShareNewTasks: (share) => {
      const reply = deferred();
      asked.push({ share, reply });
      return reply.promise;
    },
  };
  const app = await renderSettings(ctx, { newTasksShared }, held);
  fireEvent.click(toggle());
  assert.deepEqual(
    asked.map(({ share }) => share),
    [false],
  );
  // It shows what the Host has, not what was asked for, and takes no second
  // change meanwhile.
  assert.equal(toggle().getAttribute("aria-checked"), "true");
  assert.equal(disabled(), true);
  await act(async () => asked[0].reply.resolve(false));
  assert.equal(shown(failure), true);
  assert.equal(disabled(), false);

  fireEvent.click(toggle());
  assert.equal(shown(failure), false);
  await act(async () => asked[1].reply.reject(new Error("gone")));
  assert.equal(shown(failure), true);

  fireEvent.click(toggle());
  await act(async () => asked[2].reply.resolve(true));
  app.rerender({
    newTasksNotShared: { reason: "turned_off", path: newTasksShared.path },
  });
  assert.equal(shown(failure), false);
  assert.equal(toggle().getAttribute("aria-checked"), "false");
  fireEvent.click(toggle());
  assert.equal(asked[3].share, true);
  await act(async () => asked[3].reply.resolve(true));

  // Nothing can be recorded in settings the Host could not read.
  held.settingsReadFailed = true;
  app.rerender({ newTasksShared });
  assert.equal(disabled(), true);
});

test("the Instructions section reads and saves the global instructions through the Host", async (ctx) => {
  const app = await renderSettings(ctx);
  // Nothing is read until the section opens.
  assert.equal(app.named("instructions.readGlobal").length, 0);
  openSection("settings.instructions");
  assert.equal(app.named("instructions.readGlobal").length, 1);
  await act(async () =>
    app.named("instructions.readGlobal")[0].reply.resolve({
      path: "/home/person/AGENTS.md",
      state: "ready",
      text: "Be brief.",
      revision: "r1",
      byteLength: "9",
      reason: null,
      limitBytes: 1000,
    }),
  );
  const editor = screen.getByRole("textbox", {
    name: text("settings.instructions.global"),
  });
  fireEvent.change(editor, { target: { value: "Be brief. Cite sources." } });
  fireEvent.click(
    screen.getByRole("button", { name: text("settings.instructions.save") }),
  );
  assert.deepEqual(app.named("instructions.saveGlobal")[0].values, [
    "r1",
    "Be brief. Cite sources.",
  ]);
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "saved", revision: "r2" }),
  );
  assert.equal(shown(text("settings.instructions.saved")), true);
  // The file is outside the snapshot: neither the read nor the save waits
  // for a committed view.
  assert.equal(app.refreshes.length, 0);
});

/** The global instructions file as the Host reads it, holding `words`. */
function instructionsFile(words, revision) {
  return {
    path: "/home/person/AGENTS.md",
    state: "ready",
    text: words,
    revision,
    byteLength: String(words.length),
    reason: null,
    limitBytes: 1000,
  };
}
const instructionsEditor = () =>
  screen.queryByRole("textbox", {
    name: text("settings.instructions.global"),
  });
const instructionsShown = () => instructionsEditor() !== null;
/** Answers the `index`th read of the global instructions. */
async function answerRead(app, index, answer) {
  await act(async () =>
    app.named("instructions.readGlobal")[index].reply.resolve(answer),
  );
}
function saveInstructions() {
  fireEvent.click(
    screen.getByRole("button", { name: text("settings.instructions.save") }),
  );
}

test("a failed read of the global instructions says so, and Reload reads the file again", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await act(async () =>
    app.named("instructions.readGlobal")[0].reply.reject(new Error("lost")),
  );
  assert.equal(shown(text("settings.instructions.load_failed")), true);
  fireEvent.click(
    screen.getByRole("button", { name: text("settings.instructions.reload") }),
  );
  assert.equal(app.named("instructions.readGlobal").length, 2);
  assert.equal(shown(text("settings.instructions.loading")), true);
  assert.equal(shown(text("settings.instructions.load_failed")), false);
  await answerRead(app, 1, instructionsFile("Be brief.", "r1"));
  assert.equal(instructionsEditor().value, "Be brief.");
});

test("a reload of the global instructions waits for the Host, then shows the file as it is now", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await answerRead(app, 0, instructionsFile("Be brief.", "r1"));
  fireEvent.change(instructionsEditor(), { target: { value: "Mine." } });
  saveInstructions();
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "conflict", revision: "r9" }),
  );
  assert.equal(shown(text("settings.instructions.conflict")), true);
  fireEvent.click(
    screen.getByRole("button", { name: text("settings.instructions.reload") }),
  );
  assert.equal(app.named("instructions.readGlobal").length, 2);
  // Until the Host answers, the editor waits and shows no text.
  assert.equal(shown(text("settings.instructions.loading")), true);
  assert.equal(instructionsShown(), false);
  await answerRead(app, 1, instructionsFile("Outside.", "r9"));
  assert.equal(instructionsEditor().value, "Outside.");
  assert.equal(shown(text("settings.instructions.loading")), false);
  assert.equal(shown(text("settings.instructions.conflict")), false);
});

test("a new generation reads the global instructions again; the old text, draft and notice go at once", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await answerRead(app, 0, instructionsFile("Be brief.", "r1"));
  fireEvent.change(instructionsEditor(), { target: { value: "Mine." } });
  saveInstructions();
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "saved", revision: "r2" }),
  );
  assert.equal(shown(text("settings.instructions.saved")), true);
  await app.raise("onGeneration", "2");
  assert.equal(shown(text("settings.instructions.saved")), false);
  assert.equal(instructionsShown(), false);
  assert.equal(shown(text("settings.instructions.loading")), true);
  await app.raise("onSecurityInvalidated", "2", "2");
  await app.raise("onReady", true);
  assert.equal(app.named("instructions.readGlobal").length, 2);
  await answerRead(app, 1, instructionsFile("Outside.", "r3"));
  assert.equal(instructionsEditor().value, "Outside.");
});

test("a new security epoch reads the global instructions again; the old draft and notice go at once", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await answerRead(app, 0, instructionsFile("Be brief.", "r1"));
  fireEvent.change(instructionsEditor(), { target: { value: "Mine." } });
  saveInstructions();
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "conflict", revision: "r9" }),
  );
  assert.equal(shown(text("settings.instructions.conflict")), true);
  await app.raise("onSecurityInvalidated", "2", "1");
  assert.equal(shown(text("settings.instructions.conflict")), false);
  assert.equal(instructionsShown(), false);
  assert.equal(app.named("instructions.readGlobal").length, 2);
  await answerRead(app, 1, instructionsFile("Outside.", "r9"));
  assert.equal(instructionsEditor().value, "Outside.");
});

test("a read of the global instructions that answers in a newer generation is not shown", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await app.raise("onGeneration", "2");
  await app.raise("onSecurityInvalidated", "2", "2");
  await app.raise("onReady", true);
  assert.equal(app.named("instructions.readGlobal").length, 2);
  await answerRead(app, 0, instructionsFile("Old.", "r1"));
  assert.equal(instructionsShown(), false);
  await answerRead(app, 1, instructionsFile("New.", "r2"));
  assert.equal(instructionsEditor().value, "New.");
});

test("the global instructions are not read before the generation's first snapshot", async (ctx) => {
  const app = await renderSettings(ctx);
  await app.raise("onGeneration", "2");
  await app.raise("onReady", true);
  openSection("settings.instructions");
  assert.equal(app.named("instructions.readGlobal").length, 0);
  assert.equal(shown(text("settings.instructions.loading")), true);
  await app.raise("onSecurityInvalidated", "2", "2");
  assert.equal(app.named("instructions.readGlobal").length, 1);
});

test("a save of the global instructions answered in a newer generation shows nothing", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await answerRead(app, 0, instructionsFile("Be brief.", "r1"));
  fireEvent.change(instructionsEditor(), { target: { value: "Mine." } });
  saveInstructions();
  await app.raise("onGeneration", "2");
  await app.raise("onSecurityInvalidated", "2", "2");
  await app.raise("onReady", true);
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "saved", revision: "r2" }),
  );
  await answerRead(app, 1, instructionsFile("Fresh.", "r5"));
  assert.equal(instructionsEditor().value, "Fresh.");
  assert.equal(shown(text("settings.instructions.saved")), false);
  assert.equal(shown(text("settings.instructions.saving")), false);
});

/**
 * The editor with this feature's hook and without the generation key the
 * Instructions section gives it: what a stale answer leaves is what the
 * editor itself does with it.
 */
function UnkeyedInstructions() {
  const { file, save } = useGlobalInstructions();
  return createElement(GlobalInstructionsSettings, {
    file,
    save,
    disabled: false,
  });
}

async function renderUnkeyedInstructions(ctx) {
  const host = hostHarness(ctx);
  await host.start((wrapper) =>
    render(createElement(UnkeyedInstructions), { wrapper }),
  );
  return host;
}

test("without the generation key, a save of the global instructions answered in a newer generation ends Saving and shows nothing", async (ctx) => {
  const app = await renderUnkeyedInstructions(ctx);
  await answerRead(app, 0, instructionsFile("Base.", "r1"));
  fireEvent.change(instructionsEditor(), { target: { value: "Mine." } });
  saveInstructions();
  await app.raise("onGeneration", "2");
  await app.raise("onSecurityInvalidated", "2", "2");
  await app.raise("onReady", true);
  await answerRead(app, 1, instructionsFile("Fresh.", "r5"));
  assert.equal(shown(text("settings.instructions.saving")), true);
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "saved", revision: "r2" }),
  );
  assert.equal(shown(text("settings.instructions.saving")), false);
  assert.equal(shown(text("settings.instructions.saved")), false);
  assert.equal(shown(text("settings.instructions.save_failed")), false);
  assert.equal(instructionsEditor().value, "Fresh.");
});

test("without the generation key, a save of the global instructions answered after a security epoch change shows nothing", async (ctx) => {
  const app = await renderUnkeyedInstructions(ctx);
  await answerRead(app, 0, instructionsFile("Base.", "r1"));
  fireEvent.change(instructionsEditor(), { target: { value: "Mine." } });
  saveInstructions();
  await app.raise("onSecurityInvalidated", "2", "1");
  await answerRead(app, 1, instructionsFile("Base.", "r1"));
  await act(async () =>
    app
      .named("instructions.saveGlobal")[0]
      .reply.resolve({ outcome: "saved", revision: "r2" }),
  );
  assert.equal(shown(text("settings.instructions.saved")), false);
  assert.equal(shown(text("settings.instructions.saving")), false);
  assert.equal(instructionsEditor().value, "Base.");
});

test("the Instructions editor waits while the session is unavailable", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.instructions");
  await act(async () =>
    app.named("instructions.readGlobal")[0].reply.resolve({
      path: "/home/person/AGENTS.md",
      state: "ready",
      text: "Be brief.",
      revision: "r1",
      byteLength: "9",
      reason: null,
      limitBytes: 1000,
    }),
  );
  const editor = () =>
    screen.getByRole("textbox", {
      name: text("settings.instructions.global"),
    });
  assert.equal(editor().disabled, false);
  await app.raise("onReady", false);
  assert.equal(editor().disabled, true);
});

test("the Models section waits while a configuration command another view started is in flight", async (ctx) => {
  const held = {};
  const app = await renderSettings(ctx, {}, held);
  openSection("settings.models");
  const add = () =>
    screen.getByRole("button", { name: text("settings.custom_model_add") });
  assert.equal(add().disabled, false);
  await act(async () => held.models.refreshCatalog());
  assert.equal(app.named("models.refreshCatalog").length, 1);
  assert.equal(add().disabled, true);
  await act(async () =>
    app
      .named("models.refreshCatalog")[0]
      .reply.resolve({ accepted: true, errorCode: "none" }),
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(add().disabled, false);
});

test("the Models section waits for the session", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.models");
  const add = () =>
    screen.getByRole("button", { name: text("settings.custom_model_add") });
  assert.equal(add().disabled, false);
  await app.raise("onReady", false);
  assert.equal(add().disabled, true);
});

test("the user-added models form belongs to its generation: a new one closes what was open", async (ctx) => {
  const app = await renderSettings(ctx);
  openSection("settings.models");
  fireEvent.click(
    screen.getByRole("button", { name: text("settings.custom_model_add") }),
  );
  // The form's own dialog, over the Settings page's.
  const open = () =>
    screen
      .queryAllByRole("dialog")
      .some((dialog) => !dialog.classList.contains("settings-page"));
  assert.equal(open(), true);
  await app.raise("onGeneration", "2");
  await app.raise("onSecurityInvalidated", "2", "2");
  await app.raise("onReady", true);
  await waitFor(() => assert.equal(open(), false));
});

/** The result of a sign-out of the person's, as the account settles it. */
function writeAccountFeedback(key, id, details = {}) {
  feedbackWriter.update((current) =>
    observeFeedback(
      current,
      key,
      "result",
      attentionStatus(id, { scope: "account" }, details),
    ),
  );
}

test("the Account section shows the result of an operation asked for here until dismissed, then focuses its heading", async (ctx) => {
  await renderSettings(ctx);
  await act(async () => {
    writeAccountFeedback(
      "account:logout",
      "account.feedback.credential_delete",
      {
        diagnostic: "account trace",
      },
    );
    feedbackWriter.update((current) =>
      observeFeedback(
        current,
        "models:catalog",
        "result",
        attentionStatus(
          "model_setup.catalog_failed",
          { scope: "execution" },
          { diagnostic: "catalog trace" },
        ),
      ),
    );
  });
  openSection("settings.account");
  const section = document.getElementById("settings-account");
  const title = text("account.feedback.credential_delete");
  assert.equal(section.textContent.includes(title), true);
  assert.equal(
    section.textContent.includes(text("model_setup.catalog_failed")),
    false,
  );
  // The account's diagnostics, and none of another audience's.
  assert.equal(section.textContent.includes(text("account.diagnostics")), true);

  // The page focuses the heading as the section opens; the dismissal must
  // bring it back from the notice.
  const heading = section.querySelector("h2");
  await waitFor(() => assert.equal(document.activeElement === heading, true));
  const dismiss = within(section).getByRole("button", {
    name: text("feedback.dismiss"),
  });
  dismiss.focus();
  assert.equal(document.activeElement === dismiss, true);
  fireEvent.click(dismiss);
  assert.equal(section.textContent.includes(title), false);
  await waitFor(() => assert.equal(document.activeElement === heading, true));
});

test("the Account section shows no diagnostics when the account's results have none", async (ctx) => {
  await renderSettings(ctx);
  await act(async () => {
    writeAccountFeedback(
      "account:logout",
      "account.feedback.credential_delete",
    );
    feedbackWriter.update((current) =>
      observeFeedback(
        current,
        "models:catalog",
        "result",
        attentionStatus(
          "model_setup.catalog_failed",
          { scope: "execution" },
          { diagnostic: "catalog trace" },
        ),
      ),
    );
  });
  openSection("settings.account");
  const section = document.getElementById("settings-account");
  assert.equal(
    section.textContent.includes(text("account.feedback.credential_delete")),
    true,
  );
  assert.equal(
    section.textContent.includes(text("account.diagnostics")),
    false,
  );
});

const signedOut = {
  ...fixture.account,
  state: "signed_out",
  actions: { ...fixture.account.actions, login: true },
};

test("the Account section's operations wait for one in flight and for the session", async (ctx) => {
  const app = await renderSettings(ctx, { account: signedOut });
  openSection("settings.account");
  const login = () =>
    screen.getByRole("button", { name: text("account.login") });
  assert.equal(login().disabled, false);
  fireEvent.click(login());
  await act(async () => {});
  assert.equal(app.named("account.beginLogin").length, 1);
  assert.equal(login().disabled, true);
  await act(async () =>
    app
      .named("account.beginLogin")[0]
      .reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  await act(async () => app.refreshes.at(-1)?.resolve());
  await waitFor(() => assert.equal(login().disabled, false));
  await app.raise("onReady", false);
  assert.equal(login().disabled, true);
});

test("the Account section's cancel waits for a cancellation in flight", async (ctx) => {
  const cancelling = {
    ...fixture.account,
    state: "authorizing",
    actions: { ...fixture.account.actions, cancel: true },
  };
  const app = await renderSettings(ctx, { account: cancelling });
  // The account offers a cancel in the snapshot it accepted.
  await act(async () =>
    snapshotWriter.accept({
      ...snapshotWith({ account: cancelling }),
      securityEpoch: "1",
    }),
  );
  openSection("settings.account");
  const cancel = () =>
    within(document.getElementById("settings-account")).getByRole("button", {
      name: text("common.cancel"),
    });
  assert.equal(cancel().disabled, false);
  fireEvent.click(cancel());
  await act(async () => {});
  assert.equal(app.named("account.cancelOperation").length, 1);
  assert.equal(cancel().disabled, true);
});

test("an archived task shows the diagnostics of its own feedback only", async (ctx) => {
  await renderSettings(ctx, {
    taskIndex: [archivedTask("t1", "Report"), archivedTask("t2", "Draft")],
  });
  await act(async () => {
    feedbackWriter.observeLocal(
      "task:t1",
      attentionStatus(
        "permission.change.not_confirmed",
        { scope: "task", taskId: "t1" },
        { diagnostic: "disk full" },
      ),
    );
    // Another Task's result, with nothing to diagnose.
    feedbackWriter.observeLocal(
      "task:t2",
      attentionStatus("permission.change.not_confirmed", {
        scope: "task",
        taskId: "t2",
      }),
    );
  });
  openSection("settings.archived_tasks");
  const rows = within(
    screen.getByRole("list", { name: text("settings.archived_tasks") }),
  ).getAllByRole("listitem");
  const row = (title) => rows.find((item) => item.textContent.includes(title));
  const label = text("task.operation_diagnostics");
  assert.equal(row("Report").textContent.includes(label), true);
  assert.equal(row("Draft").textContent.includes(label), false);
});

test("archived task actions wait for a synchronized session", async (ctx) => {
  const app = await renderSettings(ctx, {
    taskIndex: [archivedTask("t1", "Report")],
  });
  openSection("settings.archived_tasks");
  assert.equal(shown(text("archive.sync_unavailable")), false);
  await app.raise("onReady", false);
  assert.equal(shown(text("archive.sync_unavailable")), true);
});
