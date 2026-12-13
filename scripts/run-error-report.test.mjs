import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

const fixture = JSON.parse(
  readFileSync(
    "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
    "utf8",
  ),
);
const modelError = JSON.parse(
  readFileSync("src/product/control/model_error.fixture", "utf8"),
);
const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
dom.window.PointerEvent ??= dom.window.MouseEvent;
// The app shell is under test here; the logo's canvas has its own tests.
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

const { act, cleanup, render, screen, waitFor, within } =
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
const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

// The settings the Host keeps; the Renderer stores none of them.
let hostSettings;
let legacyImports;

test.beforeEach(() => {
  hostSettings = {
    displayLanguage: null,
    automaticErrorReports: true,
    modelSetupIntroduced: true,
    available: true,
  };
  legacyImports = [];
  window.localStorage.clear();
  window.sessionStorage.clear();
});
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

/**
 * The whole app with "Failed task", whose Run ended with a refused request,
 * and "Other task". `describe` is what the Host says about a crash summary
 * and detailed logs.
 */
async function renderApp(
  ctx,
  describe = { crashBytes: null, detailLogs: false, automaticReports: true },
) {
  const snapshot = structuredClone(fixture);
  const run = structuredClone(fixture.tasks[0].runs[0]);
  Object.assign(run, {
    phase: "failed",
    activity: null,
    finishedAtUnixMs: String(Date.now() + 60_000),
    terminal: {
      outcome: "failed",
      cause: "provider_failure",
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      environmentFault: null,
      modelError: { ...modelError, category: "invalid_request" },
      feedback: { guidance: "none", reason: null, offerInputPreparation: true },
    },
  });
  const failed = structuredClone(fixture.tasks[0]);
  Object.assign(failed, {
    title: "Failed task",
    activeOperation: null,
    currentRunId: "0",
    currentRunPhase: null,
    runs: [run],
  });
  failed.skillCatalog.availability = "unavailable";
  const other = structuredClone(failed);
  Object.assign(other, { id: "4", recentOrder: "2", title: "Other task" });
  other.runs = [];
  snapshot.tasks = [failed, other];
  let revision;
  let described = 0;
  const sent = [];
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onAppRevision: (callback) => {
      revision = callback;
      return () => {};
    },
    connect: async () => "1",
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => productStateFixture(snapshot, scope),
    "skills.readScope": async () => null,
    submitFeedback: async (report) => {
      sent.push(report);
      return { requestId: "1", state: "sent", reportId: "FB-1" };
    },
    describeFeedback: async () => {
      described += 1;
      return describe;
    },
    describeSettings: async () => ({ ...hostSettings }),
    updateSettings: async (change) => {
      Object.assign(hostSettings, change);
      return { accepted: true, settings: { ...hostSettings } };
    },
    importLegacySettings: async (values) => {
      legacyImports.push(values);
      Object.assign(hostSettings, values);
      return { accepted: true, settings: { ...hostSettings } };
    },
  }))
    if (name.startsWith("skills."))
      ctx.mock.method(
        SkillRequests.prototype,
        name.slice("skills.".length),
        fn,
      );
    else ctx.mock.method(BridgeClient.prototype, name, fn);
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
  await waitFor(() => assert.ok(revision));
  const user = userEvent.setup({ document: dom.window.document });
  return {
    user,
    sent,
    described: () => described,
    open: async (title) =>
      user.click(
        (await screen.findAllByRole("button", { name: new RegExp(title) }))[0],
      ),
    publish: async () => {
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      await act(async () =>
        revision(snapshot.revision, snapshot.securityEpoch ?? "1"),
      );
    },
  };
}

test("a model error is reported once without asking to attach the session", async (ctx) => {
  const app = await renderApp(ctx);
  await app.open("Failed task");
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.equal(app.sent[0].kind, "error");
  assert.equal(app.sent[0].automatic, true);
  assert.equal(app.sent[0].diagnostics.category, "invalid_request");
  assert.equal(app.sent[0].transcript, undefined);
  assert.equal(app.sent[0].taskId, undefined);
  // No notice offers to attach the session, above the composer or anywhere.
  assert.equal(document.querySelectorAll(".feedback-notice").length, 0);
  // A boolean: a failed assertion on a jsdom node would print the window.
  assert.equal(
    screen.queryByRole("button", { name: /attach/i }) !== null,
    false,
  );

  // A new revision, another Task and back again report the Run no more.
  await app.publish();
  await app.open("Other task");
  await app.open("Failed task");
  await screen.findAllByRole("button", { name: /Failed task/ });
  assert.equal(app.sent.length, 1);
  assert.equal(document.querySelectorAll(".feedback-notice").length, 0);
});

test("a previous run that did not exit cleanly is reported once, silently, while automatic reports are on", async (ctx) => {
  const app = await renderApp(ctx, {
    crashBytes: "39",
    detailLogs: false,
    automaticReports: true,
  });
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.deepEqual(
    { ...app.sent[0], key: undefined },
    {
      kind: "error",
      description: "",
      key: undefined,
      crash: true,
      automatic: true,
    },
  );
  // Nothing asks the user about it.
  assert.equal(screen.queryByRole("dialog") !== null, false);
  cleanup();

  hostSettings.automaticErrorReports = false;
  const quiet = await renderApp(ctx, {
    crashBytes: "39",
    detailLogs: false,
    automaticReports: true,
  });
  await quiet.open("Other task");
  assert.equal(quiet.sent.length, 0);
});

test("automatic reports turned off in an older release stay off: the choice reaches the Host before anything is reported", async (ctx) => {
  window.localStorage.setItem(
    "metawork.feedback.automatic-error-reports",
    "false",
  );
  const app = await renderApp(ctx, {
    crashBytes: "39",
    detailLogs: false,
    automaticReports: true,
  });
  await waitFor(() =>
    assert.deepEqual(legacyImports, [{ automaticErrorReports: false }]),
  );
  await waitFor(() => assert.ok(app.described() >= 1));
  await app.open("Failed task");
  await app.publish();
  // Neither the crash summary nor the Run's model error went out.
  assert.equal(app.sent.length, 0);
  assert.equal(
    window.localStorage.getItem("metawork.feedback.automatic-error-reports"),
    null,
  );
});

test("a problem reported from the title bar starts with no session attached and names the Task and its Run", async (ctx) => {
  const app = await renderApp(ctx);
  await app.open("Failed task");
  await waitFor(() => assert.equal(app.sent.length, 1));
  await app.user.click(
    screen.getByRole("button", {
      name: translate("en-US", "report.report_problem"),
    }),
  );
  const dialog = await screen.findByRole("dialog");
  assert.equal(
    dialog.textContent.includes(translate("en-US", "report.privacy_note")),
    true,
  );
  assert.equal(
    dialog.textContent.includes(translate("en-US", "report.detail_logs_note")),
    false,
  );
  assert.equal(
    within(dialog).getByRole("checkbox").getAttribute("aria-checked"),
    "false",
  );
  await app.user.type(
    within(dialog).getByRole("textbox"),
    "It edited the wrong file",
  );
  await app.user.click(
    within(dialog).getByRole("button", {
      name: translate("en-US", "report.send"),
    }),
  );
  await waitFor(() => assert.equal(app.sent.length, 2));
  assert.equal(app.sent[1].kind, "bug");
  assert.equal(app.sent[1].taskId, "3");
  assert.equal(app.sent[1].runId, "7");
  assert.equal(app.sent[1].transcript, undefined);
  assert.equal(app.sent[1].automatic, undefined);
});

test("the report dialog says when the logs hold detailed diagnostics", async (ctx) => {
  const app = await renderApp(ctx, {
    crashBytes: null,
    detailLogs: true,
    automaticReports: true,
  });
  await app.open("Failed task");
  await app.user.click(
    screen.getByRole("button", {
      name: translate("en-US", "report.report_problem"),
    }),
  );
  const dialog = await screen.findByRole("dialog");
  await waitFor(() =>
    assert.equal(
      dialog.textContent.includes(
        translate("en-US", "report.detail_logs_note"),
      ),
      true,
    ),
  );
});

test("a development build sends no automatic reports", async (ctx) => {
  const app = await renderApp(ctx, {
    crashBytes: "39",
    detailLogs: false,
    automaticReports: false,
  });
  await waitFor(() => assert.ok(app.described() >= 1));
  await app.open("Failed task");
  await screen.findAllByRole("button", { name: /Failed task/ });
  await app.publish();
  // Neither the crash summary nor the Run's model error went out.
  assert.equal(app.sent.length, 0);
});
