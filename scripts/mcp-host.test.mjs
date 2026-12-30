import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { initialViewScope } from "../frontend/src/contracts/contracts.ts";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The MCP page and a Run's installation cards as the app mounts them
// (McpManagement, McpRunInstallations): their Host commands run through
// useHostCommand, in the generation that sent them. The page's own behavior
// is covered by mcp-page.test.mjs.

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
  FormData: dom.window.FormData,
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
const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { McpManagement } = await vite.ssrLoadModule(
  "/src/features/mcp/McpManagement.tsx",
);
const { McpRunInstallations } = await vite.ssrLoadModule(
  "/src/features/mcp/McpRunInstallations.tsx",
);
const { McpPage } = await vite.ssrLoadModule("/src/features/mcp/McpPage.tsx");
const { McpInstallationCard } = await vite.ssrLoadModule(
  "/src/features/mcp/McpInstallationCard.tsx",
);
const { useMcpCommands, useMcpInstallationCommands } = await vite.ssrLoadModule(
  "/src/features/mcp/hooks.ts",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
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

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

const github = {
  id: "github-binding",
  displayName: "GitHub",
  namespace: "github",
  transport: "streamable_http",
  authMode: "oauth",
  negotiation: "automatic",
  timeoutMs: 30_000,
  taskReferenceCount: 0,
  applyStatus: "current",
  connection: {
    kind: "streamable_http",
    endpoint: "https://github.example/mcp",
    headers: [],
    registrationKind: "automatic",
    clientId: null,
    tokenEndpointAuthMethod: null,
    clientSecretStatus: "not_required",
  },
  approvalStatus: "approved",
  authorizationStatus: "ready",
  canAuthorize: false,
  desiredEnabled: true,
  runtimeStatus: "ready",
  connectionRecovery: null,
  newTaskAccess: "available",
  diagnostic: null,
  connectionTest: {
    status: "untested",
    toolCount: 0,
    issueCount: 0,
    diagnostic: null,
    httpStatus: null,
  },
  authorizationFailure: null,
  tools: [
    {
      name: "search_repositories",
      discovered: true,
      desiredAllowed: true,
      availableToNewTasks: true,
    },
  ],
};
const notion = {
  ...github,
  id: "notion-binding",
  displayName: "Notion",
  namespace: "notion",
  connection: { ...github.connection, endpoint: "https://notion.example/mcp" },
  authorizationStatus: "reauth_required",
  canAuthorize: true,
  runtimeStatus: "needs_authentication",
  newTaskAccess: "unavailable",
  tools: [],
};

const operation = {
  serverId: "installed-server",
  taskId: "3",
  runId: "7",
  revision: "2",
  desiredGeneration: "9",
  displayName: "Installed MCP",
  phase: "connecting",
  failure: null,
  authorizationFailure: null,
  targetOrigin: null,
  command: "node",
  canCancel: true,
  missingCredentials: [],
};

/** The snapshot the connection reads for the MCP page. */
function mcpSnapshot(change = () => undefined) {
  const state = structuredClone(fixture);
  Object.assign(state.capabilities, {
    mcpManagement: true,
    mcpConnectionApproval: true,
    mcpSecretCapture: true,
    mcpSecretMaxBytes: 2560,
    mcpOAuth: true,
  });
  state.mcp = {
    availability: "ready",
    managementHealth: "ready",
    operation: "idle",
    configurationApply: "idle",
    authorizationOperation: { kind: "idle" },
    desiredGeneration: "7",
    runtimeAlignment: "current",
    redacted: false,
    servers: [structuredClone(github)],
    retainedMemberCount: 0,
    applyFailureCount: 0,
    runtimeUncertain: false,
    runtimeTimeoutLimitMs: 120000,
    closeWarning: null,
  };
  change(state);
  return productStateFixture(state, {
    ...initialViewScope,
    management: "mcp",
  });
}

const requestNames = [
  "cancelInstallation",
  "probeHttpDraft",
  "verifyAndAddHttpDraft",
  "createHttpServer",
  "updateStdioConnection",
  "updateHttpConnection",
  "renameServer",
  "approveConnection",
  "captureSecret",
  "authorizeOAuth",
  "cancelAuthorization",
  "setServerEnabled",
  "setAllowedTools",
  "removeServer",
  "testConnection",
  "applyConfiguration",
  "refreshCatalog",
];

/**
 * `view` under a HostProvider whose AppConnection never talks to a Host:
 * the test raises its callbacks. The session starts ready in generation
 * "1"; `refreshes` holds each wait for a committed view, which the test
 * ends; `sent` records the requests the client was given.
 */
async function renderHosted(ctx, view, replies = {}) {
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
    mcp: Object.fromEntries(
      requestNames.map((name) => [
        name,
        (...values) => {
          sent.push([name, ...values]);
          return replies[name]?.(...values) ?? Promise.resolve(undefined);
        },
      ]),
    ),
  };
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
      createElement(HostProvider, { client }, view),
    ),
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return { raise, refreshes, sent };
}

/** The MCP page as App mounts it, on the given snapshot. */
function renderMcp(ctx, snapshot, replies) {
  snapshotWriter.accept(snapshot);
  return renderHosted(
    ctx,
    createElement(McpManagement, {
      pluginNavigation: null,
      loading: createElement("p", null, "Loading the plugins"),
      query: "",
      onQuery() {},
    }),
    replies,
  );
}

const toggle = () => screen.getByRole("switch", { name: "GitHub enabled" });
const locked = (element) => element.getAttribute("aria-disabled") === "true";
const shown = (text) => document.body.textContent.includes(text);
const disabledNotice =
  "Server disabled. Tasks stop using it from their next turn.";
const failedNotice =
  "The change could not be completed. The last confirmed state is unchanged.";

/**
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, the whole document and React's fibers
 * included, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

test("the page shows the committed snapshot's MCP view, and loads until it has one", async (ctx) => {
  snapshotWriter.accept(mcpSnapshot());
  const view = createElement(McpManagement, {
    pluginNavigation: null,
    loading: createElement("p", null, "Loading the plugins"),
    query: "",
    onQuery() {},
  });
  await renderHosted(ctx, view);
  assert.ok(toggle());
  await act(async () => snapshotWriter.clear());
  assert.ok(shown("Loading the plugins"));
  assertNotShown(
    screen.queryByRole("switch", { name: "GitHub enabled" }),
    "the server",
  );
});

test("a change the Host saved waits for the committed view in its generation, then shows", async (ctx) => {
  const { refreshes, sent } = await renderMcp(ctx, mcpSnapshot(), {
    setServerEnabled: async () => ({
      outcome: "saved",
      desiredGeneration: "8",
    }),
  });
  fireEvent.click(toggle());
  assert.deepEqual(sent, [["setServerEnabled", "7", "github-binding", false]]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(locked(toggle()), true);
  assert.equal(shown(disabledNotice), false);
  await act(async () => refreshes[0].resolve());
  assert.equal(shown(disabledNotice), true);
  assert.equal(locked(toggle()), false);
});

test("a change the Host did not make reads no committed view", async (ctx) => {
  const { refreshes } = await renderMcp(ctx, mcpSnapshot(), {
    setServerEnabled: async () => ({
      outcome: "unchanged",
      desiredGeneration: "7",
    }),
  });
  fireEvent.click(toggle());
  await waitFor(() =>
    assert.equal(shown("No configuration change was needed."), true),
  );
  assert.equal(refreshes.length, 0);
});

test("a failed change reads the committed view too, then shows the failure", async (ctx) => {
  const { refreshes } = await renderMcp(ctx, mcpSnapshot(), {
    setServerEnabled: async () => {
      throw new Error("rejected");
    },
  });
  fireEvent.click(toggle());
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(shown(failedNotice), false);
  await act(async () => refreshes[0].resolve());
  assert.equal(shown(failedNotice), true);
});

test("the catalog refresh reads the committed view after any result", async (ctx) => {
  const { refreshes, sent } = await renderMcp(ctx, mcpSnapshot(), {
    refreshCatalog: async () => ({ outcome: "rejected" }),
  });
  fireEvent.click(screen.getByRole("button", { name: "Refresh tools" }));
  assert.deepEqual(sent, [["refreshCatalog"]]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(shown("The catalog refresh was rejected."), false);
  await act(async () => refreshes[0].resolve());
  assert.equal(shown("The catalog refresh was rejected."), true);
});

test("cancelling an authorization reads no committed view", async (ctx) => {
  const snapshot = mcpSnapshot((state) => {
    state.mcp.servers = [structuredClone(notion)];
    state.mcp.authorizationOperation = {
      kind: "awaiting_browser",
      serverId: "notion-binding",
      operationId: "oauth-op-7",
    };
  });
  const { refreshes, sent } = await renderMcp(ctx, snapshot, {
    cancelAuthorization: async () => ({ outcome: "cancelled" }),
  });
  fireEvent.click(screen.getByRole("button", { name: /Notion/ }));
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  await waitFor(() =>
    assert.equal(shown("Local authorization wait cancelled."), true),
  );
  assert.deepEqual(sent, [["cancelAuthorization", "oauth-op-7"]]);
  assert.equal(refreshes.length, 0);
});

// A result of an older generation never reaches the page.

test("a result that arrives in a newer generation is dropped: no refresh, nothing in flight", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderMcp(ctx, mcpSnapshot(), {
    setServerEnabled: () => reply.promise,
  });
  fireEvent.click(toggle());
  await waitFor(() => assert.equal(locked(toggle()), true));
  await raise("onGeneration", "2");
  // The new generation's page has nothing in flight.
  assert.equal(locked(toggle()), false);
  await act(async () =>
    reply.resolve({ outcome: "saved", desiredGeneration: "8" }),
  );
  assert.equal(refreshes.length, 0);
  assert.equal(shown(disabledNotice), false);
  assert.equal(locked(toggle()), false);
});

test("a failure that arrives in a newer generation shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderMcp(ctx, mcpSnapshot(), {
    setServerEnabled: () => reply.promise,
  });
  fireEvent.click(toggle());
  await raise("onGeneration", "2");
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(refreshes.length, 0);
  assert.equal(shown(failedNotice), false);
});

test("a new generation shows a page of its own: an open form and its draft close", async (ctx) => {
  const { raise } = await renderMcp(ctx, mcpSnapshot());
  fireEvent.click(screen.getByRole("button", { name: "Add manually" }));
  const dialog = screen.getByRole("dialog", { name: "Add a connector" });
  fireEvent.change(within(dialog).getByLabelText("Display name"), {
    target: { value: "Local search" },
  });
  await raise("onGeneration", "2");
  assertNotShown(
    screen.queryByRole("dialog", { name: "Add a connector" }),
    "the form",
  );
  fireEvent.click(screen.getByRole("button", { name: "Add manually" }));
  assert.equal(screen.getByLabelText("Display name").value, "");
});

test("a retry is not offered while the session is unavailable", async (ctx) => {
  const snapshot = mcpSnapshot((state) => {
    state.mcp.runtimeAlignment = "restart_required";
  });
  const { raise, sent } = await renderMcp(ctx, snapshot, {
    applyConfiguration: async () => ({ outcome: "started" }),
  });
  const retry = screen.getByRole("button", { name: "Retry connection" });
  assert.equal(retry.disabled, false);
  await raise("onReady", false);
  assert.equal(retry.disabled, true);
  fireEvent.click(retry);
  assert.equal(shown("Connectors are currently unavailable."), false);
  assert.deepEqual(sent, []);
  await raise("onReady", true);
  assert.equal(retry.disabled, false);
});

/** A Run's installation cards as App composes them into the Task view. */
function renderRunInstallations(ctx, replies) {
  return renderHosted(
    ctx,
    createElement(McpRunInstallations, {
      installation: { operations: [operation], notice: null },
      taskId: "3",
      runId: "7",
      disabled: false,
      secretMaxBytes: 2560,
    }),
    replies,
  );
}

const cancelInstallation = () =>
  screen.getByRole("button", { name: "Cancel installation" });

test("an installation card's change waits for the committed view in its generation", async (ctx) => {
  const { refreshes, sent } = await renderRunInstallations(ctx, {
    cancelInstallation: async () => ({
      outcome: "saved",
      desiredGeneration: "10",
    }),
  });
  fireEvent.click(cancelInstallation());
  assert.deepEqual(sent, [["cancelInstallation", "installed-server", "2"]]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(cancelInstallation().disabled, true);
  await act(async () => refreshes[0].resolve());
  assert.equal(cancelInstallation().disabled, false);
});

test("an installation card in a newer generation has nothing in flight, and the old result shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderRunInstallations(ctx, {
    cancelInstallation: () => reply.promise,
  });
  fireEvent.click(cancelInstallation());
  assert.equal(cancelInstallation().disabled, true);
  await raise("onGeneration", "2");
  assert.equal(cancelInstallation().disabled, false);
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(refreshes.length, 0);
  assertNotShown(screen.queryByRole("alert"), "a failure");
  assert.equal(cancelInstallation().disabled, false);
});

// Without the generation key: the page or card that sent a command stays
// mounted in the new generation, and its own cleanup must end what it holds
// in flight once the old result arrives (the stale rejection).

/** The MCP page with the feature's commands, as one generation's page. */
function UnkeyedMcpPage({ snapshot }) {
  const commands = useMcpCommands();
  return createElement(McpPage, {
    pluginNavigation: null,
    management: snapshot.mcp,
    installationOperations: snapshot.mcpInstallation.operations,
    onCancelInstallation: commands.cancelInstallation,
    onCaptureInstallation: commands.captureInstallation,
    capabilities: {
      connectionApproval: snapshot.capabilities.mcpConnectionApproval,
      secretCapture: snapshot.capabilities.mcpSecretCapture,
      secretMaxBytes: snapshot.capabilities.mcpSecretMaxBytes,
      oauth: snapshot.capabilities.mcpOAuth,
    },
    query: "",
    disabled: false,
    onQuery() {},
    onProbeHttpDraft: commands.probeHttpDraft,
    onVerifyAndAddHttpDraft: commands.verifyAndAddHttpDraft,
    onCreateOAuthHttp: commands.createOAuthHttp,
    onUpdateStdio: commands.updateStdio,
    onUpdateHttp: commands.updateHttp,
    onRename: commands.rename,
    onApprove: commands.approve,
    onCaptureSecret: commands.captureSecret,
    onAuthorize: commands.authorize,
    onCancelAuthorization: commands.cancelAuthorization,
    onSetEnabled: commands.setEnabled,
    onSetAllowedTools: commands.setAllowedTools,
    onRemove: commands.remove,
    onTest: commands.test,
    onApply: commands.apply,
    onRefresh: commands.refresh,
  });
}

function renderUnkeyedMcp(ctx, replies) {
  const snapshot = mcpSnapshot();
  return renderHosted(
    ctx,
    createElement(UnkeyedMcpPage, { snapshot }),
    replies,
  );
}

test("without the generation key, an older generation's change ends what is in flight and shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderUnkeyedMcp(ctx, {
    setServerEnabled: () => reply.promise,
  });
  fireEvent.click(toggle());
  await waitFor(() => assert.equal(locked(toggle()), true));
  await raise("onGeneration", "2");
  // The same page: its command is still in flight.
  assert.equal(locked(toggle()), true);
  await act(async () =>
    reply.resolve({ outcome: "saved", desiredGeneration: "8" }),
  );
  assert.equal(locked(toggle()), false);
  assert.equal(refreshes.length, 0);
  assert.equal(shown(disabledNotice), false);
  assert.equal(shown(failedNotice), false);
});

test("without the generation key, an older generation's connection test is no longer in flight and shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise } = await renderUnkeyedMcp(ctx, {
    testConnection: () => reply.promise,
  });
  fireEvent.click(screen.getByRole("button", { name: /GitHub/ }));
  const dialog = within(screen.getByRole("dialog", { name: "GitHub" }));
  const testButton = dialog.getByRole("button", { name: "Test connection" });
  fireEvent.click(testButton);
  assert.equal(testButton.disabled, true);
  await raise("onGeneration", "2");
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(testButton.disabled, false);
  assert.equal(shown("Testing…"), false);
  assert.equal(shown("Connection testing is temporarily unavailable."), false);
});

/** An installation card with the feature's commands, unkeyed. */
function UnkeyedInstallationCard() {
  const commands = useMcpInstallationCommands();
  return createElement(McpInstallationCard, {
    operation,
    onCancelInstallation: commands.cancelInstallation,
    onCaptureInstallation: commands.captureInstallation,
  });
}

test("without the generation key, an installation card's older result ends its pending and shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderHosted(
    ctx,
    createElement(UnkeyedInstallationCard),
    { cancelInstallation: () => reply.promise },
  );
  fireEvent.click(cancelInstallation());
  assert.equal(cancelInstallation().disabled, true);
  await raise("onGeneration", "2");
  assert.equal(cancelInstallation().disabled, true);
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(cancelInstallation().disabled, false);
  assert.equal(refreshes.length, 0);
  assertNotShown(screen.queryByRole("alert"), "a failure");
});
