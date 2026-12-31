import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, StrictMode } from "react";
import { createServer } from "vite";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";
import { runToolsLoaderFor } from "./test-support/run-tools-fixture.mjs";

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
const { TaskRequests } = await vite.ssrLoadModule(
  "/src/services/requests/tasks.ts",
);
const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
const { taskProblemRequest } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskContent.tsx",
);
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
 * and detailed logs; `account` is what it says about the login.
 */
async function renderApp(
  ctx,
  describe = { crashBytes: null, detailLogs: false, automaticReports: true },
  runCount = 1,
  account = {},
) {
  const snapshot = structuredClone(fixture);
  Object.assign(snapshot.account, account);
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
      feedback: { guidance: "none", reason: null },
      executionLoss: null,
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
  if (runCount > 1)
    failed.runs = Array.from({ length: runCount }, (_, index) => ({
      ...run,
      id: String(index + 1),
      input: { ...run.input, text: `prompt ${index + 1}` },
    }));
  failed.skillCatalog.availability = "unavailable";
  const other = structuredClone(failed);
  Object.assign(other, { id: "4", recentOrder: "2", title: "Other task" });
  other.runs = [];
  snapshot.tasks = [failed, other];
  let revision;
  let described = 0;
  const sent = [];
  const scopes = [];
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
    fetchSnapshot: async (scope) => {
      scopes.push(scope);
      return productStateFixture(snapshot, scope);
    },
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
    snapshot,
    scopes,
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

const crashFound = {
  crashBytes: "39",
  detailLogs: false,
  automaticReports: true,
};
/** The Host has a login to restore and does not know yet whose it is. */
const restoring = {
  state: "checking",
  accountId: "",
  displayName: "",
  emailHint: "",
  phoneHint: "",
};

/** Keeps the wait for the login, so that a test decides when it ends. */
function holdLoginWait(ctx) {
  const held = new Map();
  const { setTimeout: start, clearTimeout: stop } = window;
  let last = 0;
  ctx.mock.method(window, "setTimeout", (run, delay, ...values) => {
    if (!(delay > 5_000 && delay <= 10_000))
      return start.call(window, run, delay, ...values);
    last -= 1;
    held.set(last, { run, delay });
    return last;
  });
  ctx.mock.method(window, "clearTimeout", (timer) => {
    if (!held.delete(timer)) stop.call(window, timer);
  });
  return {
    waiting: () => held.size,
    left: () => [...held.values()][0].delay,
    end: () =>
      act(async () => {
        for (const [timer, { run }] of [...held]) {
          held.delete(timer);
          run();
        }
      }),
  };
}

for (const [name, outcome] of [
  ["restored", { ...fixture.account }],
  ["not there", { ...restoring, state: "signed_out" }],
  [
    "not restored for a failure",
    { ...restoring, errorCode: "metask_service_unavailable" },
  ],
])
  test(`the report of an unclean exit waits for the login, and goes once when it is ${name}`, async (ctx) => {
    const wait = holdLoginWait(ctx);
    const app = await renderApp(ctx, crashFound, 1, restoring);
    await waitFor(() => assert.equal(wait.waiting(), 1));
    await app.open("Other task");
    assert.equal(app.sent.length, 0);

    Object.assign(app.snapshot.account, outcome);
    await app.publish();
    await waitFor(() => assert.equal(app.sent.length, 1));
    assert.equal(app.sent[0].crash, true);
    assert.equal(app.sent[0].automatic, true);
    // Nothing is left waiting, and a later change of login sends no other.
    assert.equal(wait.waiting(), 0);
    Object.assign(app.snapshot.account, restoring, { errorCode: "none" });
    await app.publish();
    Object.assign(app.snapshot.account, fixture.account);
    await app.publish();
    await app.open("Failed task");
    await waitFor(() => assert.equal(app.sent.length, 2));
    assert.equal(app.sent[1].crash, undefined);
  });

test("the report of an unclean exit goes after ten seconds when the login has no outcome, and only once", async (ctx) => {
  const wait = holdLoginWait(ctx);
  const app = await renderApp(ctx, crashFound, 1, restoring);
  await waitFor(() => assert.equal(wait.waiting(), 1));
  // A sign-in begun over the login being restored is no outcome.
  app.snapshot.account.state = "authorizing";
  await app.publish();
  await app.open("Other task");
  assert.equal(wait.waiting(), 1);
  assert.equal(app.sent.length, 0);
  await wait.end();
  assert.equal(app.sent.length, 1);
  assert.equal(app.sent[0].crash, true);
  Object.assign(app.snapshot.account, fixture.account);
  await app.publish();
  await app.open("Other task");
  assert.equal(app.sent.length, 1);
  assert.equal(wait.waiting(), 0);
});

test("the report of an unclean exit goes once under StrictMode, and a lost connection neither drops it nor starts its wait over", async (ctx) => {
  const { useFeedbackReports } = await vite.ssrLoadModule(
    "/src/features/feedback/FeedbackReports.tsx",
  );
  const wait = holdLoginWait(ctx);
  const sent = [];
  const client = {
    describeFeedback: async () => crashFound,
    submitFeedback: async (report) => sent.push(report),
  };
  const setting = { enabled: true, record: async () => true };
  const names = new Map();
  const tasks = [];
  function Reports({ connected, account }) {
    useFeedbackReports(client, connected, tasks, account, setting, names);
    return null;
  }
  const language = {
    locale: "en-US",
    t: (id, values) => translate("en-US", id, values),
  };
  const view = (connected, account) =>
    createElement(
      StrictMode,
      null,
      createElement(
        I18nContext.Provider,
        { value: language },
        createElement(Reports, { connected, account }),
      ),
    );
  const pending = { ...fixture.account, ...restoring };
  const { rerender } = render(view(true, pending));
  await waitFor(() => assert.equal(wait.waiting(), 1));
  const whole = wait.left();
  rerender(view(false, pending));
  assert.equal(wait.waiting(), 0);
  await new Promise((resolve) => setTimeout(resolve, 60));
  rerender(view(true, pending));
  assert.equal(wait.waiting(), 1);
  assert.ok(wait.left() <= whole - 40, `${wait.left()} of ${whole} ms left`);
  assert.equal(sent.length, 0);

  rerender(view(true, fixture.account));
  await waitFor(() => assert.equal(sent.length, 1));
  rerender(view(false, fixture.account));
  rerender(view(true, pending));
  rerender(view(true, fixture.account));
  await new Promise((resolve) => setTimeout(resolve, 20));
  assert.equal(sent.length, 1);
});

test("automatic reports turned off while the login is restored send nothing", async (ctx) => {
  const wait = holdLoginWait(ctx);
  const app = await renderApp(ctx, crashFound, 1, restoring);
  await waitFor(() => assert.equal(wait.waiting(), 1));
  await app.user.click(
    screen.getByRole("button", { name: /Account and application menu/ }),
  );
  await app.user.click(
    await screen.findByRole("menuitem", { name: "Settings" }),
  );
  await app.user.click(
    await screen.findByRole("switch", {
      name: translate("en-US", "report.automatic_errors"),
    }),
  );
  await waitFor(() => assert.equal(wait.waiting(), 0));
  assert.equal(hostSettings.automaticErrorReports, false);
  Object.assign(app.snapshot.account, fixture.account);
  await app.publish();
  assert.equal(app.sent.length, 0);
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

test("the title bar reports only the latest failure and keeps its primary cause", () => {
  const task = structuredClone(fixture.tasks[0]);
  const run = task.runs[0];
  const request = () =>
    taskProblemRequest(task, (id, values) => translate("zh-CN", id, values));
  task.currentRunId = "0";
  task.binding.model = "new-model";
  run.phase = "failed";
  run.terminal = { outcome: "failed", cause: "tool_failure", modelError };
  const failure = request();
  assert.equal(failure.kind, "error");
  assert.equal(failure.errorSummary, translate("zh-CN", "cause.tool_failure"));
  assert.equal(failure.model, run.execution.model);
  assert.deepEqual(failure.diagnostics, {
    source: "run",
    category: "tool_failure",
  });

  task.currentRunId = "8";
  assert.equal(request().runId, "8");
  assert.equal(request().kind, "bug");
  assert.equal(request().diagnostics, undefined);
  task.currentRunId = "0";
  task.runs.push({
    ...run,
    id: "8",
    phase: "completed",
    terminal: { outcome: "completed" },
  });
  assert.equal(request().kind, "bug");
  assert.equal(request().errorSummary, undefined);
});

test("the report can still be previewed and sent after removing the conversation", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx);
  await app.open("Failed task");
  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const dialog = within(await screen.findByRole("dialog"));
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await app.user.click(await dialog.findByRole("button", { name: "Back" }));
  assert.equal(app.sent.length, 0);
  const attach = dialog.getByRole("checkbox");
  assert.equal(attach.getAttribute("aria-checked"), "true");
  await app.user.click(attach);
  assert.equal(attach.getAttribute("aria-checked"), "false");
  assert.equal(dialog.queryAllByRole("radio").length, 0);
  assert.equal(dialog.getByRole("textbox").required, false);
  assert.equal(dialog.getByRole("textbox").value, "");
  assert.equal(
    dialog.getByRole("textbox").placeholder,
    translate("en-US", "report.description_optional"),
  );
  assert.ok(
    dialog.getByText(
      translate("en-US", "run.model_error.category.invalid_request"),
    ),
  );
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await dialog.findByText("logs.zip");
  assert.equal(dialog.queryByText("transcript.jsonl"), null);
  assert.equal(dialog.queryByText("Show conversation"), null);
  assert.equal(app.sent.length, 0);
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  assert.equal(app.sent.length, 1);
  const [report] = app.sent;
  assert.equal(report.kind, "error");
  assert.equal(report.description, "");
  assert.equal("errorSummary" in report, false);
  assert.equal(report.taskId, "3");
  assert.equal(report.runId, "7");
  assert.equal(report.model, fixture.tasks[0].runs[0].execution.model);
  assert.equal(report.diagnostics.source, "run");
  assert.equal(report.diagnostics.category, "invalid_request");
  assert.equal(report.diagnostics.requestId, modelError.requestId);
  assert.equal("message" in report.diagnostics, false);
  assert.equal(report.transcript, undefined);
  assert.equal(report.automatic, undefined);
});

test("the Run menu opens feedback directly with its conversation preselected", async (ctx) => {
  const app = await renderApp(ctx);
  await app.open("Failed task");
  await waitFor(() => assert.equal(app.sent.length, 1));
  await app.user.click(screen.getByRole("button", { name: "Run actions" }));
  const report = await screen.findByRole("menuitem", {
    name: "Report this error",
  });
  assert.equal(
    screen.queryByRole("menuitem", { name: "View run details" }),
    null,
  );
  await app.user.click(report);
  const dialog = await screen.findByRole("dialog", { name: "Report an error" });
  assert.equal(app.sent.length, 1);
  assert.ok(
    within(dialog).getByText(
      translate("en-US", "run.model_error.category.invalid_request"),
    ),
  );
  assert.equal(
    dialog.textContent.includes(translate("en-US", "report.privacy_note")),
    true,
  );
  assert.equal(
    dialog.textContent.includes(translate("en-US", "report.detail_logs_note")),
    false,
  );
  const attach = within(dialog).getByRole("checkbox");
  assert.equal(attach.getAttribute("aria-checked"), "true");
  await app.user.click(attach);
  await app.user.type(within(dialog).getByRole("textbox"), "Failed twice");
  await app.user.click(
    within(dialog).getByRole("button", {
      name: translate("en-US", "report.send_report"),
    }),
  );
  await waitFor(() => assert.equal(app.sent.length, 2));
  assert.equal(app.sent[1].kind, "error");
  assert.equal(app.sent[1].description, "Failed twice");
  assert.equal(app.sent[1].diagnostics.requestId, modelError.requestId);
  assert.equal(app.sent[1].taskId, "3");
  assert.equal(app.sent[1].runId, "7");
  assert.equal(app.sent[1].transcript, undefined);
  assert.equal(app.sent[1].automatic, undefined);
});

test("an error report sends the preselected conversation once without a preview or confirmation", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx);
  await app.open("Failed task");
  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const dialog = within(await screen.findByRole("dialog"));
  const attach = dialog.getByRole("checkbox", {
    name: /full conversation for “Failed task”.*tool inputs and outputs/,
  });
  assert.equal(attach.getAttribute("aria-checked"), "true");
  assert.ok(dialog.getByRole("button", { name: "Preview" }));
  assert.equal(
    dialog.queryByRole("button", { name: "Preview conversation" }),
    null,
  );
  assert.equal(app.sent.length, 0);
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.equal(screen.queryByRole("alertdialog"), null);
  assert.equal(app.sent[0].kind, "error");
  assert.equal(app.sent[0].description, "");
  assert.ok(app.sent[0].transcript);
});

test("the error report preview shows the reason, model, description and attachments before sending", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx);
  await app.open("Failed task");
  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const popup = await screen.findByRole("dialog");
  const dialog = within(popup);
  await app.user.type(dialog.getByRole("textbox"), "Failed twice");
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await dialog.findByText("Report preview");
  assert.ok(
    dialog.getByText(
      translate("en-US", "run.model_error.category.invalid_request"),
    ),
  );
  assert.ok(
    dialog.getByText(
      translate("en-US", "report.preview_model", {
        model: fixture.tasks[0].runs[0].execution.model,
      }),
    ),
  );
  assert.ok(dialog.getByText("Failed twice"));
  assert.ok(dialog.getByText("logs.zip"));
  assert.ok(dialog.getByText("transcript.jsonl"));
  assert.equal(popup.querySelector("details").open, false);
  await app.user.click(dialog.getByText("Show conversation"));
  const transcript = popup.querySelector(
    "details[open] [data-speaker=user] p",
  ).textContent;
  assert.equal(transcript, fixture.tasks[0].runs[0].input.text);
  assert.ok(dialog.getByText("You"));
  assert.doesNotMatch(
    popup.querySelector(".feedback-transcript").textContent,
    /"blocks"|"role"/,
  );
  assert.equal(app.sent.length, 0);
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.equal(screen.queryByRole("alertdialog"), null);
  assert.equal(app.sent[0].description, "Failed twice");
  assert.deepEqual(JSON.parse(app.sent[0].transcript), {
    role: "user",
    blocks: [{ type: "text", text: transcript }],
  });
});

test("the last five turns expand to a hundred without changing the report", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx, undefined, 100);
  await app.open("Failed task");
  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const popup = await screen.findByRole("dialog");
  const dialog = within(popup);
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await dialog.findByText(/Showing the last 5 of 100 turns/);
  await app.user.click(dialog.getByText("Show conversation"));
  const visible = () =>
    popup.querySelector("details[open] .feedback-transcript").textContent;
  assert.equal(visible().match(/prompt \d+/g).length, 5);
  assert.match(visible(), /prompt 96.*prompt 100/s);
  await app.user.click(dialog.getByRole("button", { name: "Show more" }));
  const all = visible();
  assert.equal(all.match(/prompt \d+/g).length, 100);
  assert.equal(dialog.queryByText(/Showing the last 5/), null);
  assert.equal(app.sent.length, 0);
  await app.user.click(dialog.getByText("Show conversation"));
  await dialog.findByText(/Showing the last 5 of 100 turns/);
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  await waitFor(() => assert.equal(app.sent.length, 1));
  const messages = app.sent[0].transcript.trim().split("\n").map(JSON.parse);
  assert.deepEqual(
    messages.map((message) => message.blocks[0].text),
    all.match(/prompt \d+/g),
  );
});

test("the conversation, its fault notice and the report's preview follow a connector's name", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const alias = "mcp__mw310qa__a3a93d9e801b144047ef6e3d9778488c";
  const app = await renderApp(ctx);
  const [task] = app.snapshot.tasks;
  const [run] = task.runs;
  Object.assign(run.terminal, {
    outcome: "stopped",
    cause: "environment_unavailable",
    modelError: null,
    environmentFault: {
      kind: "connector",
      connectorNamespace: "mw310qa",
      tool: alias,
      code: "instance_unavailable",
    },
    feedback: { guidance: "review_connector", reason: null },
  });
  run.tools = [
    {
      id: "call-1",
      order: "1",
      afterOutputCount: 0,
      name: alias,
      mcpToolName: "qa_stamp",
      connectorNamespace: "mw310qa",
      approvalRequestId: null,
      bash: null,
      presentation: null,
      errorDetail: `User denied ${alias}`,
      input: '{"stamp":1}',
      progress: "",
      content: `Permission denied for ${alias}`,
      state: "failed",
      isError: true,
      elapsedMs: "1",
      inputTruncated: false,
      progressTruncated: false,
      contentTruncated: false,
      redacted: false,
      fileRefs: [],
    },
  ];
  delete run.toolLog;
  ctx.mock.method(
    TaskRequests.prototype,
    "process",
    runToolsLoaderFor(task.runs, app.snapshot.securityEpoch),
  );
  const rename = async (displayName) => {
    app.snapshot.mcpConnectors = displayName
      ? [{ namespace: "mw310qa", displayName }]
      : [];
    await app.publish();
  };
  await rename("MW310QA");
  await app.open("Failed task");
  const exchange = () =>
    document.querySelector(`[data-run-id="${run.id}"]`).textContent;
  const row = (name) =>
    screen.findByRole("button", {
      name: translate("en-US", "run.process.toggle_tool", {
        name: `${translate("en-US", "process.mcp.step")} ${name}`,
      }),
    });
  const denied = (name) => exchange().includes(`User denied ${name}`);
  await app.user.click(await row("MW310QA · qa_stamp"));
  assert.match(exchange(), /Failure reason/);
  assert.equal(denied("MW310QA · qa_stamp"), true);
  const faults = (name) =>
    exchange().includes(
      translate("en-US", "run.environment_fault.connector", { name }),
    );
  assert.equal(faults("MW310QA"), true);

  await rename("Stamps");
  await row("Stamps · qa_stamp");
  assert.equal(denied("Stamps · qa_stamp"), true);
  assert.doesNotMatch(exchange(), /MW310QA/);
  assert.equal(faults("Stamps"), true);

  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const popup = await screen.findByRole("dialog");
  await app.user.click(within(popup).getByRole("button", { name: "Preview" }));
  await app.user.click(await within(popup).findByText("Show conversation"));
  const titles = () =>
    [...popup.querySelectorAll(".feedback-tool summary")].map(
      (title) => title.textContent,
    );
  const expected = (name) => [
    translate("en-US", "report.tool_input", { name }),
    translate("en-US", "report.tool_error", { name }),
  ];
  assert.deepEqual(titles(), expected("Stamps · qa_stamp"));
  await rename(null);
  await waitFor(() => assert.deepEqual(titles(), expected("qa_stamp")));
  // What is sent keeps the name the model called.
  await app.user.click(
    within(popup).getByRole("button", { name: "Send report" }),
  );
  await waitFor(() => assert.equal(app.sent.length, 1));
  const uses = app.sent[0].transcript
    .trim()
    .split("\n")
    .flatMap((line) => JSON.parse(line).blocks)
    .filter((block) => block.type === "tool_use");
  assert.deepEqual(
    uses.map((block) => block.name),
    [alias],
  );
  assert.doesNotMatch(app.sent[0].transcript, /Stamps|mcpToolName/);

  assert.equal(denied("qa_stamp"), true);
  assert.doesNotMatch(exchange(), /Stamps|mcp__/);
  // The Connectors page never opened: the names came with this one.
  assert.equal(
    app.scopes.some((scope) => scope.management === "mcp"),
    false,
  );
});

test("oversized conversations page in both directions without losing text or splitting emoji", async () => {
  const { TranscriptPreview } = await vite.ssrLoadModule(
    "/src/features/feedback/FeedbackReports.tsx",
  );
  const user = userEvent.setup({ document: dom.window.document });
  const transcript = "x".repeat(199_999) + "😀end\n";
  const { container } = render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(TranscriptPreview, {
        excerpt: {
          turns: [[{ role: "assistant", text: transcript }]],
          first: 1,
          last: 1,
        },
        connectorNames: new Map(),
      }),
    ),
  );
  await user.click(screen.getByText("Show conversation"));
  const visible = () =>
    container.querySelector('[data-speaker="assistant"] p').textContent;
  const first = visible();
  assert.equal(first.length, 199_999);
  await user.click(screen.getByRole("button", { name: "Show more" }));
  assert.ok(screen.getByText(/Page 2 of 2/));
  assert.equal(first + visible(), transcript);
  const next = screen.getByRole("button", { name: "Next page" });
  assert.ok(next.disabled);
  await user.click(screen.getByRole("button", { name: "Previous page" }));
  assert.equal(visible(), first);
  await user.click(next);
  assert.equal(visible(), "😀end\n");
});

test("a historical error preview starts at the selected Run and can show later turns", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx, undefined, 3);
  await app.open("Failed task");
  const actions = await screen.findAllByRole("button", { name: "Run actions" });
  await app.user.click(actions[1]);
  await app.user.click(
    await screen.findByRole("menuitem", { name: "Report this error" }),
  );
  const dialog = within(await screen.findByRole("dialog"));
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await dialog.findByText(/Showing turns 1–2 of 3/);
  await app.user.click(dialog.getByText("Show conversation"));
  assert.ok(dialog.getByText(/prompt 2/));
  assert.equal(dialog.queryByText(/prompt 3/), null);
  await app.user.click(dialog.getByRole("button", { name: "Show more" }));
  assert.ok(dialog.getByText(/prompt 3/));
  assert.equal(app.sent.length, 0);
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.equal(app.sent[0].runId, "2");
  assert.match(app.sent[0].transcript, /prompt 1.*prompt 2.*prompt 3/s);
});

test("an ordinary problem sends the preselected conversation without preview or confirmation", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx);
  await app.open("Other task");
  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const dialog = within(await screen.findByRole("dialog"));
  assert.equal(
    dialog.getByRole("checkbox").getAttribute("aria-checked"),
    "true",
  );
  await app.user.type(dialog.getByRole("textbox"), "Wrong result");
  assert.ok(dialog.getByRole("button", { name: "Preview" }));
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.equal(screen.queryByRole("alertdialog"), null);
  assert.equal(app.sent[0].kind, "bug");
  assert.equal(app.sent[0].description, "Wrong result");
  assert.equal(app.sent[0].transcript, "");
});

test("an ordinary problem needs a description to send from either step", async (ctx) => {
  const app = await renderApp(ctx);
  await app.open("Other task");
  await app.user.click(
    screen.getByRole("button", { name: "Report a problem" }),
  );
  const dialog = within(await screen.findByRole("dialog"));
  assert.equal(dialog.queryAllByRole("radio").length, 0);
  const attach = dialog.getByRole("checkbox");
  await app.user.click(attach);
  assert.equal(attach.getAttribute("aria-checked"), "false");
  const send = () => dialog.getByRole("button", { name: "Send report" });
  assert.equal(dialog.getByRole("textbox").required, true);
  await app.user.type(dialog.getByRole("textbox"), "  ");
  assert.equal(send().disabled, true);
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await dialog.findByText("logs.zip");
  assert.equal(dialog.queryByText("transcript.jsonl"), null);
  assert.equal(send().disabled, true);
  await app.user.click(dialog.getByRole("button", { name: "Back" }));
  await app.user.clear(dialog.getByRole("textbox"));
  await app.user.type(dialog.getByRole("textbox"), "Wrong result");
  await app.user.click(send());
  assert.equal(app.sent[0].kind, "bug");
  assert.equal(app.sent[0].diagnostics, undefined);
  assert.equal(app.sent[0].transcript, undefined);
});

test("a suggestion can preview a selected conversation and send it without confirmation", async (ctx) => {
  hostSettings.automaticErrorReports = false;
  const app = await renderApp(ctx);
  await app.user.click(
    screen.getByRole("button", { name: "Account and application menu" }),
  );
  await app.user.click(
    await screen.findByRole("menuitem", { name: "Send feedback" }),
  );
  const dialog = within(await screen.findByRole("dialog"));
  const field = dialog.getByRole("textbox");
  const send = dialog.getByRole("button", { name: "Send report" });
  assert.equal(field.required, true);
  const select = dialog.getByRole("combobox", { name: /full conversation/ });
  assert.match(select.textContent, /Don't attach/);
  await app.user.click(select);
  await app.user.click(
    await screen.findByRole("option", { name: "Failed task" }),
  );
  assert.equal(send.disabled, true);
  await app.user.type(field, "Improve the layout");
  assert.equal(send.disabled, false);
  await app.user.click(dialog.getByRole("button", { name: "Preview" }));
  await dialog.findByText("Report preview");
  assert.ok(dialog.getByText("Improve the layout"));
  assert.ok(dialog.getByText("logs.zip"));
  assert.ok(dialog.getByText("transcript.jsonl"));
  assert.ok(dialog.getByText("Show conversation"));
  assert.equal(app.sent.length, 0);
  await app.user.click(dialog.getByRole("button", { name: "Send report" }));
  await waitFor(() => assert.equal(app.sent.length, 1));
  assert.equal(screen.queryByRole("alertdialog"), null);
  assert.equal(app.sent[0].kind, "suggestion");
  assert.equal(app.sent[0].description, "Improve the layout");
  assert.ok(app.sent[0].transcript);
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
