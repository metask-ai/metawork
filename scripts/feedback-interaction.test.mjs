import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement, StrictMode } from "react";
import { createServer } from "vite";
import { holdSyncFailures } from "./test-support/sync-failures.mjs";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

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
await holdSyncFailures(vite);
const { default: App } = await vite.ssrLoadModule("/src/app/App.tsx");
const { BridgeClient, BridgeCommandTimeoutError } = await vite.ssrLoadModule(
  "/src/services/client.ts",
);
const { AccountRequests } = await vite.ssrLoadModule(
  "/src/services/requests/account.ts",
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

async function setup(
  ctx,
  errorCode = "metask_service_unavailable",
  account = {},
) {
  const snapshot = structuredClone(fixture);
  snapshot.tasks = [];
  Object.assign(snapshot.account, {
    state: "signed_out",
    actions: {
      cancel: false,
      retry: false,
      login: true,
      logout: false,
      clear: false,
    },
    unreachable: false,
    attempt: null,
    accountId: "",
    displayName: "",
    emailHint: "",
    phoneHint: "",
    errorCode,
    safeDiagnostic: "request-id: example-safe-id\n<plain text>",
    ...account,
  });
  let revision;
  const controls = {
    failRead: false,
    attempts: 0,
    reads: 0,
    invoke: null,
    generation: "1",
  };
  // The attempt a receipt names ends as the account it leaves.
  const ended = (action) => {
    const attemptId = String(controls.attempts);
    const failed = snapshot.account.errorCode !== "none";
    snapshot.account.attempt = {
      id: attemptId,
      action,
      outcome: failed ? "failed" : "succeeded",
      errorCode: snapshot.account.errorCode,
      safeDiagnostic: snapshot.account.safeDiagnostic,
    };
    return { accepted: true, errorCode: "none", attemptId };
  };
  for (const [name, fn] of Object.entries({
    available: () => true,
    onShortcut: () => () => {},
    onHostSignal: () => () => {},
    onTaskOpen: () => () => {},
    onAppRevision: (callback) => {
      revision = callback;
      return () => {};
    },
    connect: async () => controls.generation,
    disconnect: async () => {},
    ping: async () => {},
    fetchSnapshot: async (scope) => {
      controls.reads++;
      if (controls.failRead) throw new Error("fixture sync unavailable");
      return productStateFixture(snapshot, scope);
    },
    "account.beginLogin": async () => {
      controls.attempts++;
      if (controls.invoke) return controls.invoke();
      // The intermediate errorCode=none commit was coalesced: same error remains.
      snapshot.revision = String(BigInt(snapshot.revision) + 2n);
      return ended("begin_login");
    },
    "account.retryRefresh": async () => {
      controls.attempts++;
      if (controls.invoke) return controls.invoke();
      return ended("retry_refresh");
    },
  }))
    if (name.startsWith("account."))
      ctx.mock.method(
        AccountRequests.prototype,
        name.slice("account.".length),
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
  await waitFor(() =>
    assert.ok(document.querySelector(".account-identity-trigger")),
  );
  await waitFor(() =>
    assert.equal(document.querySelector(".sidebar-new-task").disabled, false),
  );
  return {
    controls,
    snapshot,
    publish: async () => {
      snapshot.revision = String(BigInt(snapshot.revision) + 1n);
      await act(async () =>
        revision(snapshot.revision, snapshot.securityEpoch ?? "1"),
      );
    },
    openAccount: async () => {
      const user = userEvent.setup({ document });
      await user.click(
        screen.getByRole("button", {
          name: /Account and application menu/,
        }),
      );
      await user.click(
        await screen.findByRole("menuitem", { name: "Settings" }),
      );
      await user.click(screen.getByRole("link", { name: "Account" }));
      return user;
    },
    closeSettings: async () => {
      fireEvent.click(
        screen.getByRole("button", { name: "Back to main view" }),
      );
      await waitFor(() =>
        assert.ok(
          !document.querySelector(".settings-page"),
          "settings must close",
        ),
      );
    },
  };
}

test("dismissing a refresh scheduling failure keeps its live recovery action available", async (ctx) => {
  const app = await setup(ctx, "refresh_schedule_failed");
  Object.assign(app.snapshot.account, {
    state: "authenticated",
    actions: {
      ...app.snapshot.account.actions,
      retry: true,
      login: false,
      logout: true,
    },
    accountId: "1",
    displayName: "Fixture account",
  });
  await app.publish();
  const user = await app.openAccount();
  await user.click(screen.getByRole("button", { name: "Dismiss this notice" }));
  assert.ok(!document.querySelector(".settings-page .feedback-notice"));
  const retry = screen.getByRole("button", { name: "Retry sign-in refresh" });
  assert.ok(
    retry.closest(".settings-identity-row"),
    "recovery belongs to the permanent Account action area",
  );
  app.controls.invoke = () => {
    app.snapshot.account.actions.retry = false;
    app.snapshot.account.errorCode = "none";
    app.snapshot.account.safeDiagnostic = "";
    app.snapshot.account.attempt = {
      id: "5",
      action: "retry_refresh",
      outcome: "succeeded",
      errorCode: "none",
      safeDiagnostic: "",
    };
    return { accepted: true, errorCode: "none", attemptId: "5" };
  };
  await user.click(retry);
  await waitFor(() => assert.equal(app.controls.attempts, 1));
  await waitFor(() =>
    assert.ok(!screen.queryByRole("button", { name: "Retry sign-in refresh" })),
  );
});

test("retrying an unconfirmed login reports only its own outcome, once", async (ctx) => {
  const app = await setup(ctx, "metask_service_unavailable", {
    state: "checking",
    actions: {
      cancel: false,
      retry: true,
      login: true,
      logout: true,
      clear: false,
    },
  });
  const user = await app.openAccount();
  const attempt = {
    id: "9",
    action: "retry_refresh",
    outcome: null,
    errorCode: "none",
    safeDiagnostic: "",
  };
  app.controls.invoke = () => {
    app.snapshot.account.actions.retry = false;
    app.snapshot.account.attempt = { ...attempt };
    return { accepted: true, errorCode: "none", attemptId: "9" };
  };
  await user.click(screen.getByRole("button", { name: "Try again now" }));
  const notice = () =>
    document.querySelector(".settings-page .feedback-notice")?.textContent;
  await waitFor(() => assert.match(notice(), /request received/));
  const live = document.querySelector(".commandbar-alert-slot > [role=status]");
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.match(notice(), /request received/);
  assert.doesNotMatch(live.textContent, /at the time/);

  // It ends as the attempt before it did, and is reported all the same.
  app.snapshot.account.actions.retry = true;
  app.snapshot.account.attempt = {
    ...attempt,
    outcome: "failed",
    errorCode: app.snapshot.account.errorCode,
    safeDiagnostic: app.snapshot.account.safeDiagnostic,
  };
  await app.publish();
  await waitFor(() => assert.match(notice(), /at the time/));
  assert.match(live.textContent, /at the time/);
  const announced = live.firstElementChild;

  // Attempts nobody asked for say nothing new.
  for (const retry of [false, true]) {
    app.snapshot.account.actions.retry = retry;
    await app.publish();
    await new Promise((resolve) => setTimeout(resolve, 75));
  }
  assert.ok(live.firstElementChild === announced);
});

test("restored account result is local and silent; details collapse keeps focus and dismissal survives repeated snapshots", async (ctx) => {
  const app = await setup(ctx);
  const live = document.querySelector(".commandbar-alert-slot > [role=status]");
  assert.equal(live.textContent, "");
  assert.doesNotMatch(
    document.querySelector(".commandbar-alert summary").textContent,
    /Metask was unavailable/,
  );
  const user = await app.openAccount();
  assert.match(
    document.querySelector(".feedback-notice").textContent,
    /at the time/,
  );
  assert.ok(
    !document.querySelector(".feedback-notice-details"),
    "details must be collapsed",
  );
  assert.ok(
    screen.queryByRole("button", { name: "Technical details" }) === null,
  );
  const details = screen.getByText("Account diagnostics");
  await user.click(details);
  assert.equal(details.closest("details").open, true);
  assert.equal(
    document.querySelector(".feedback-diagnostics pre").textContent,
    "request-id: example-safe-id\n<plain text>",
  );
  assert.ok(
    !document.querySelector(".feedback-notice-details plain"),
    "diagnostics are plain text",
  );
  await user.click(details);
  assert.ok(
    document.activeElement === details,
    "focus stays on details button",
  );
  assert.ok(
    !document.querySelector(".feedback-notice-details"),
    "details must be collapsed",
  );
  await user.click(screen.getByRole("button", { name: "Dismiss this notice" }));
  await waitFor(() =>
    assert.ok(
      document.activeElement === document.querySelector("#settings-account h2"),
      "focus returns to Account heading",
    ),
  );
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.ok(
    !document.querySelector(".feedback-notice"),
    "notice must be absent",
  );
  await user.click(screen.getByText("Account diagnostics"));
  assert.ok(document.querySelector(".feedback-diagnostics pre"));
});

test("accepted account retry reopens the same coalesced error once and finishes the received display", async (ctx) => {
  const app = await setup(ctx);
  const user = await app.openAccount();
  await user.click(screen.getByRole("button", { name: "Dismiss this notice" }));
  await user.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /at the time/,
    ),
  );
  assert.equal(app.controls.attempts, 1);
  assert.doesNotMatch(
    document.querySelector(".feedback-notice").textContent,
    /awaiting current state/,
  );
  const live = document.querySelector(".commandbar-alert-slot > [role=status]");
  assert.match(live.textContent, /at the time/);
  const announced = live.firstElementChild;
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.ok(
    live.firstElementChild === announced,
    "repeat must not replace announcement",
  );
  assert.equal(
    document.querySelectorAll(".settings-page .feedback-notice").length,
    1,
  );
});

test("an accepted command with failed sync has only connection sync feedback; recovery observes the account result", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => {
    app.snapshot.account.errorCode = "metask_service_unavailable";
    app.snapshot.account.attempt = {
      id: "71",
      action: "begin_login",
      outcome: "failed",
      errorCode: "metask_service_unavailable",
      safeDiagnostic: app.snapshot.account.safeDiagnostic,
    };
    app.controls.failRead = true;
    return { accepted: true, errorCode: "none", attemptId: "71" };
  };
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  // Over Settings, the lost sync is the page's first line.
  await waitFor(
    () =>
      assert.match(
        document.querySelector(".page-with-notice > .connection-notice")
          ?.textContent ?? "",
        /Can.t sync right now/,
      ),
    { timeout: 7000 },
  );
  assert.ok(document.querySelector(".commandbar-alert") === null);
  assert.match(
    document.querySelector(".settings-page .feedback-notice").textContent,
    /request received/,
  );
  assert.doesNotMatch(
    document.querySelector(".settings-page").textContent,
    /latest state.*loaded|sync failed|already succeeded/i,
  );
  await app.closeSettings();
  app.controls.failRead = false;
  fireEvent.click(screen.getByRole("button", { name: "Retry syncing" }));
  await waitFor(() =>
    assert.equal(
      document.querySelector(".commandbar-alert summary")?.textContent,
      "View account operation result",
    ),
  );
  assert.ok(document.querySelector(".connection-notice") === null);
  assert.equal(app.controls.attempts, 1);
  await app.openAccount();
  assert.match(
    document.querySelector(".settings-page .feedback-notice").textContent,
    /at the time/,
  );
  assert.doesNotMatch(
    document.querySelector(".settings-page .feedback-notice").textContent,
    /request received/,
  );
});

test("a successful snapshot cannot confirm a timed out account mutation or replay it", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => {
    throw new BridgeCommandTimeoutError("metawork.account.login", 10);
  };
  const reads = app.controls.reads;
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /outcome is not confirmed/,
    ),
  );
  await waitFor(() => assert.ok(app.controls.reads > reads));
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.match(
    document.querySelector(".feedback-notice").textContent,
    /outcome is not confirmed/,
  );
  assert.equal(app.controls.attempts, 1);
});

test("an unconfirmed command cannot hide a later Account rejection in the same generation", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => {
    throw new BridgeCommandTimeoutError("metawork.account.login", 10);
  };
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /outcome is not confirmed/,
    ),
  );
  app.snapshot.account.errorCode = "metask_unauthorized";
  app.snapshot.account.safeDiagnostic = "new safe rejection";
  await app.publish();
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /rejected.*credential/i,
    ),
  );
  assert.doesNotMatch(
    document.querySelector(".feedback-notice").textContent,
    /outcome is not confirmed/,
  );
  assert.equal(app.controls.attempts, 1);
});

test("changed safe diagnostics resume recent-result observation even when the error code repeats", async (ctx) => {
  const app = await setup(ctx);
  const user = await app.openAccount();
  app.controls.invoke = () => {
    throw new BridgeCommandTimeoutError("metawork.account.login", 10);
  };
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /outcome is not confirmed/,
    ),
  );
  app.snapshot.account.safeDiagnostic = "changed safe diagnostic";
  await app.publish();
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /at the time/,
    ),
  );
  await user.click(screen.getByText("Account diagnostics"));
  assert.equal(
    document.querySelector(".feedback-notice-details").textContent,
    "changed safe diagnostic",
  );
  assert.equal(app.controls.attempts, 1);
});

test("independent account result remains accessible alongside a connection failure", async (ctx) => {
  const app = await setup(ctx);
  app.controls.failRead = true;
  await app.publish();
  // The lost sync is by the input; the account result keeps its own entry.
  await waitFor(() => assert.ok(document.querySelector(".connection-notice")), {
    timeout: 7000,
  });
  assert.equal(
    document.querySelector(".commandbar-alert summary")?.textContent,
    "View account operation result",
  );
  app.controls.failRead = false;
  const retry = screen.getByRole("button", { name: "Retry syncing" });
  act(() => retry.focus());
  fireEvent.click(retry);
  await waitFor(() =>
    assert.ok(document.querySelector(".connection-notice") === null),
  );
  assert.equal(
    document.querySelector(".commandbar-alert summary")?.textContent,
    "View account operation result",
  );
  // The retry that had the focus is gone: the focus goes back to the input.
  await waitFor(() =>
    assert.ok(
      document.activeElement?.matches("textarea"),
      "removing the focused retry returns focus to the input",
    ),
  );
});

test("a rejected command result survives unrelated snapshots and is not misreported as an accepted operation", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => ({
    accepted: false,
    errorCode: "invalid_state",
    attemptId: null,
  });
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() =>
    assert.match(
      document.querySelector(".feedback-notice")?.textContent ?? "",
      /no longer available/i,
    ),
  );
  const notice = document.querySelector(".feedback-notice").textContent;
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.equal(document.querySelector(".feedback-notice").textContent, notice);
  assert.equal(app.controls.attempts, 1);
});

test("a new authoritative recent result removes the old account error without declaring service recovery", async (ctx) => {
  const app = await setup(ctx);
  await app.openAccount();
  assert.ok(document.querySelector(".feedback-notice"));
  app.snapshot.account.errorCode = "none";
  app.snapshot.account.safeDiagnostic = "";
  await app.publish();
  await waitFor(() =>
    assert.ok(
      !document.querySelector(".settings-page .feedback-notice"),
      "account notice must be absent",
    ),
  );
  assert.ok(
    !document.querySelector(".commandbar-alert"),
    "global marker must be absent",
  );
});

test("security reset clears disclosure and dismissal; late accepted command cannot restore an old cycle", async (ctx) => {
  const app = await setup(ctx);
  const user = await app.openAccount();
  await user.click(screen.getByText("Account diagnostics"));
  let resolve;
  app.controls.invoke = () =>
    new Promise((done) => {
      resolve = done;
    });
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() => assert.equal(typeof resolve, "function"));
  app.snapshot.securityEpoch = "2";
  await app.publish();
  await waitFor(() =>
    assert.match(
      document.querySelector(".settings-page .feedback-notice")?.textContent ??
        "",
      /at the time/,
    ),
  );
  assert.ok(
    !document.querySelector(".feedback-notice-details"),
    "details must be collapsed",
  );
  await act(async () =>
    resolve({ accepted: true, errorCode: "none", attemptId: "old" }),
  );
  assert.match(
    document.querySelector(".settings-page .feedback-notice").textContent,
    /at the time/,
  );
  assert.doesNotMatch(
    document.querySelector(".settings-page .feedback-notice").textContent,
    /request received/,
  );
  assert.equal(
    screen.getByRole("button", { name: "Sign in with Metask" }).disabled,
    false,
  );
});

test("an old Account reply after security reset cannot release a newer Account busy slot", async (ctx) => {
  const app = await setup(ctx);
  await app.openAccount();
  const replies = [];
  app.controls.invoke = () => new Promise((resolve) => replies.push(resolve));
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  app.snapshot.securityEpoch = "2";
  await app.publish();
  await waitFor(() =>
    assert.equal(
      screen.getByRole("button", { name: "Sign in with Metask" }).disabled,
      false,
    ),
  );
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  assert.equal(replies.length, 2);
  await act(async () =>
    replies[0]({ accepted: true, errorCode: "none", attemptId: "old" }),
  );
  assert.equal(
    screen.getByRole("button", { name: "Sign in with Metask" }).disabled,
    true,
  );
  await act(async () =>
    replies[1]({ accepted: true, errorCode: "none", attemptId: "new" }),
  );
  await waitFor(() =>
    assert.equal(
      screen.getByRole("button", { name: "Sign in with Metask" }).disabled,
      false,
    ),
  );
});

test("the account observes a snapshot as it is accepted, before the commit that shows it", async (ctx) => {
  const app = await setup(ctx);
  const task = structuredClone(fixture.tasks[0]);
  const shown = () =>
    document.querySelector(`[data-task-id="${task.id}"]`) !== null;
  assert.equal(shown(), false);
  let observed = null;
  const stop = feedbackStore.subscribe(() => {
    if (
      observed ||
      feedbackStore.get().entries["account:operation"]?.id !==
        "account.feedback.rate_limited"
    )
      return;
    observed = {
      revision: snapshotStore.get()?.revision ?? null,
      shown: shown(),
    };
  });
  try {
    app.snapshot.tasks = [task];
    app.snapshot.account.errorCode = "metask_rate_limited";
    await app.publish();
    await waitFor(() => assert.equal(shown(), true));
  } finally {
    stop();
  }
  // Observed with its snapshot accepted, before any commit showed that
  // snapshot: the feedback renders in the same commit as the snapshot.
  assert.deepEqual(observed, {
    revision: app.snapshot.revision,
    shown: false,
  });
});

test("opening Account settings sends no account command", async (ctx) => {
  const invoked = [];
  const invoke = BridgeClient.prototype.invoke;
  ctx.mock.method(
    BridgeClient.prototype,
    "invoke",
    function (command, ...rest) {
      invoked.push(command);
      return invoke.call(this, command, ...rest);
    },
  );
  const app = await setup(ctx);
  await app.openAccount();
  await screen.findByRole("button", { name: "Sign in with Metask" });
  await app.closeSettings();
  assert.equal(app.controls.attempts, 0);
  assert.deepEqual(
    invoked.filter((command) => command.startsWith("metawork.account.")),
    [],
  );
});
