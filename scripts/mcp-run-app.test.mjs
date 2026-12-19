import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// A Run's MCP installation cards as the whole App mounts them: a decoded
// snapshot's installations show under the Run that started them while they
// are under way, wait for the user, failed or found no tools. One that is
// ready or cancelled leaves the conversation, and its Run's reply keeps its
// status bar.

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
dom.window.HTMLCanvasElement.prototype.getContext = () => null;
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

const { cleanup, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { SkillRequests } = await vite.ssrLoadModule(
  "/src/services/requests/skills.ts",
);
const { McpRequests } = await vite.ssrLoadModule(
  "/src/services/requests/mcp.ts",
);
const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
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

const taskId = fixture.tasks[0].id;
const latestId = fixture.tasks[0].runs[0].id;
const earlierId = String(BigInt(latestId) - 1n);

/** An installation the Run `runId` of the fixture's Task started. */
function installation(runId, change) {
  return {
    serverId: `server-${runId}`,
    taskId,
    runId,
    revision: "2",
    desiredGeneration: "9",
    displayName: "Project tools",
    phase: "connecting",
    failure: null,
    authorizationFailure: null,
    targetOrigin: null,
    command: "node",
    canCancel: true,
    missingCredentials: [],
    ...change,
  };
}

/** A finished Run's reply, as the Host records it. */
function finishedReply(response) {
  return {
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
        offerInputPreparation: false,
      },
      environmentFault: null,
      modelError: null,
    },
    output: {
      commentary: [],
      response,
      responseKind: "final",
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
  };
}

/**
 * A Task whose earlier and latest Runs both finished with a reply, and the
 * installations `operations` they started.
 */
async function renderApp(ctx, operations) {
  const snapshot = structuredClone(fixture);
  const latest = structuredClone(fixture.tasks[0].runs[0]);
  latest.input = { ...latest.input, text: "the latest request" };
  const earlier = structuredClone(latest);
  Object.assign(earlier, {
    id: earlierId,
    input: { ...latest.input, text: "the earlier request" },
  });
  Object.assign(earlier, finishedReply("the earlier reply"));
  Object.assign(latest, finishedReply("the latest reply"));
  const task = structuredClone(fixture.tasks[0]);
  Object.assign(task, {
    title: "Connector task",
    runs: [earlier, latest],
    currentRunPhase: null,
    activeOperation: null,
  });
  snapshot.tasks = [task];
  snapshot.mcpInstallation = { operations, notice: null };
  const settings = {
    displayLanguage: null,
    automaticErrorReports: true,
    modelSetupIntroduced: true,
    available: true,
  };
  const sent = [];
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onAppRevision: () => () => {},
    connect: async () => "1",
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => productStateFixture(snapshot, scope),
    "skills.readScope": async () => null,
    "mcp.cancelInstallation": async (...values) => {
      sent.push(values);
      return { outcome: "saved", desiredGeneration: "10" };
    },
    describeSettings: async () => ({ ...settings }),
    updateSettings: async (change) => {
      Object.assign(settings, change);
      return { accepted: true, settings: { ...settings } };
    },
    importLegacySettings: async (values) => {
      Object.assign(settings, values);
      return { accepted: true, settings: { ...settings } };
    },
  })) {
    const [owner, method] = name.startsWith("skills.")
      ? [SkillRequests.prototype, name.slice("skills.".length)]
      : name.startsWith("mcp.")
        ? [McpRequests.prototype, name.slice("mcp.".length)]
        : [BridgeClient.prototype, name];
    ctx.mock.method(owner, method, fn);
  }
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
      createElement(App),
    ),
  );
  const user = userEvent.setup({ document: dom.window.document });
  await user.click(
    (await screen.findAllByRole("button", { name: /Connector task/ }))[0],
  );
  await screen.findByText("the latest reply");
  return { user, sent };
}

/** A Run's status bar. */
const bar = (runId) =>
  document.querySelector(
    `[data-run-id="${runId}"] .message-info-bar[data-role="assistant"]`,
  );
/** The message that shows `text`. */
const message = (text) => screen.getByText(text).closest(".ai-message");

test("Runs whose installations are ready or cancelled show no card and keep their status bars in their replies", async (ctx) => {
  await renderApp(ctx, [
    installation(earlierId, { phase: "cancelled", canCancel: false }),
    installation(latestId, { phase: "ready", canCancel: false }),
  ]);
  assert.equal(screen.queryByRole("region", { name: "Connector setup" }), null);
  for (const [runId, reply] of [
    [earlierId, "the earlier reply"],
    [latestId, "the latest reply"],
  ]) {
    assert.equal(bar(runId).closest(".ai-message"), message(reply));
    assert.equal(message(reply).dataset.responseInfo, undefined);
  }
});

test("a Run that ended while its installation connects keeps the card, and the card cancels that installation", async (ctx) => {
  const { user, sent } = await renderApp(ctx, [
    installation(latestId, { phase: "connecting" }),
  ]);
  const card = await screen.findByRole("region", {
    name: "Connector setup",
  });
  // The Run ended: nothing offers to stop it, and the card is still there.
  assert.equal(screen.queryByRole("button", { name: "Stop task" }), null);
  within(card).getByText("Connecting and discovering tools…");
  // Under the latest reply, above its status bar.
  const reply = screen.getByText("the latest reply");
  assert.ok(
    reply.compareDocumentPosition(card) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(
    card.compareDocumentPosition(bar(latestId)) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(bar(latestId).closest(".ai-message"), null);
  // The earlier Run started nothing: its bar stays in its reply.
  assert.equal(
    bar(earlierId).closest(".ai-message"),
    message("the earlier reply"),
  );
  const cancel = within(card).getByRole("button", {
    name: "Cancel installation",
  });
  assert.equal(cancel.disabled, false);
  await user.click(cancel);
  await waitFor(() => assert.equal(sent.length, 1));
  assert.deepEqual(sent[0], [`server-${latestId}`, "2"]);
});
