import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The Office card as the whole App mounts it: a decoded snapshot whose Task
// page carries an Office request puts the card under that Task's latest Run,
// and its download reaches the Host with that Task and Run.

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

const { cleanup, render, screen, waitFor } =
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
const { OfficeRequests } = await vite.ssrLoadModule(
  "/src/services/requests/office.ts",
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
 * A Task with an earlier and a latest Run; `officeRequest` names the card.
 * `finished` ends both Runs with a reply.
 */
async function renderApp(ctx, officeRequest, { finished = false } = {}) {
  const snapshot = structuredClone(fixture);
  const latest = structuredClone(fixture.tasks[0].runs[0]);
  latest.input = { ...latest.input, text: "the latest request" };
  const earlier = structuredClone(latest);
  Object.assign(earlier, {
    id: String(BigInt(latest.id) - 1n),
    input: { ...latest.input, text: "the earlier request" },
  });
  const task = structuredClone(fixture.tasks[0]);
  Object.assign(task, { title: "Office task", runs: [earlier, latest] });
  if (finished) {
    Object.assign(earlier, finishedReply("the earlier reply"));
    Object.assign(latest, finishedReply("the latest reply"));
    Object.assign(task, { currentRunPhase: null, activeOperation: null });
  }
  snapshot.tasks = [task];
  snapshot.officeRequest = officeRequest;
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
    "office.answerRequest": async (...values) => {
      sent.push(values);
      return { accepted: true };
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
      : name.startsWith("office.")
        ? [OfficeRequests.prototype, name.slice("office.".length)]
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
    (await screen.findAllByRole("button", { name: /Office task/ }))[0],
  );
  await screen.findByText("the latest request");
  return { user, sent, latest, earlier };
}

test("a decoded Office request shows its card under the Task's latest Run, and its download names that Run", async (ctx) => {
  const latestId = fixture.tasks[0].runs[0].id;
  const { user, sent } = await renderApp(ctx, {
    runId: latestId,
    canDecline: true,
    canContinue: false,
    continueBlocker: null,
  });
  const card = await screen.findByRole("region", { name: "Office component" });
  assert.equal(
    screen.getAllByRole("region", { name: "Office component" }).length,
    1,
  );
  // After the latest Run's message, so under that Run and not the earlier.
  const latestInput = screen.getByText("the latest request");
  assert.ok(
    latestInput.compareDocumentPosition(card) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  await user.click(screen.getByRole("button", { name: "Download" }));
  await waitFor(() => assert.equal(sent.length, 1));
  assert.deepEqual(sent[0], ["3", latestId, 1, "install", null]);
});

test("a snapshot without an Office request shows no card", async (ctx) => {
  await renderApp(ctx, null);
  // The Task's Runs are on screen, and still no card is.
  assert.ok(screen.getByText("the earlier request"));
  assert.ok(
    screen.queryByRole("region", { name: "Office component" }) === null,
  );
});

test("an Office card reads above its Run's status bar, and a Run without one keeps the bar in its reply", async (ctx) => {
  const { latest, earlier } = await renderApp(
    ctx,
    {
      runId: fixture.tasks[0].runs[0].id,
      canDecline: true,
      canContinue: false,
      continueBlocker: null,
    },
    { finished: true },
  );
  const card = await screen.findByRole("region", { name: "Office component" });
  const bar = (run) =>
    document.querySelector(
      `[data-run-id="${run.id}"] .message-info-bar[data-role="assistant"]`,
    );
  const reply = screen.getByText("the latest reply");
  assert.ok(
    reply.compareDocumentPosition(card) & Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.ok(
    card.compareDocumentPosition(bar(latest)) &
      Node.DOCUMENT_POSITION_FOLLOWING,
  );
  assert.equal(bar(latest).closest(".ai-message"), null);
  assert.equal(
    bar(earlier).closest(".ai-message"),
    screen.getByText("the earlier reply").closest(".ai-message"),
  );
});
