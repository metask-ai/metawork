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

const text = (id, values) => translate("en-US", id, values);
/** The window's one live region, which reads out what it is given once. */
const liveRegion = () => document.querySelector(".app-window > [role=status]");
const accountNotices = () =>
  document.querySelectorAll(".settings-page .feedback-notice");

test("a sign-in refresh that cannot be scheduled says so beside its retry, until the retry restores it", async (ctx) => {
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
  assert.equal(
    accountNotices()[0]?.textContent,
    text("account.error.refresh_schedule"),
  );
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
  assert.equal(accountNotices().length, 0);
});

test("retrying an unconfirmed login reports only its own outcome, once, beside the retry", async (ctx) => {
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
  await waitFor(() => assert.equal(app.controls.attempts, 1));
  const live = liveRegion();
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  // Underway: neither a "received" nor an earlier result is shown.
  assert.equal(accountNotices().length, 0);
  assert.equal(live.textContent, "");

  // It ends as the attempt before it did, and is reported all the same.
  app.snapshot.account.actions.retry = true;
  app.snapshot.account.attempt = {
    ...attempt,
    outcome: "failed",
    errorCode: app.snapshot.account.errorCode,
    safeDiagnostic: app.snapshot.account.safeDiagnostic,
  };
  await app.publish();
  const reason = text("account.feedback.service_unavailable");
  await waitFor(() => assert.equal(accountNotices()[0]?.textContent, reason));
  assert.ok(accountNotices()[0].closest("#settings-account"));
  assert.equal(live.textContent, reason);
  const announced = live.firstElementChild;

  // Attempts nobody asked for say nothing new.
  for (const retry of [false, true]) {
    app.snapshot.account.actions.retry = retry;
    await app.publish();
    await new Promise((resolve) => setTimeout(resolve, 75));
  }
  assert.ok(live.firstElementChild === announced);
  assert.equal(accountNotices().length, 1);
});

test("a restored sign-out reason shows in Account settings without being read out; its diagnostics collapse and keep focus", async (ctx) => {
  const app = await setup(ctx);
  const live = liveRegion();
  assert.equal(live.textContent, "");
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  const user = await app.openAccount();
  const reason = text("account.feedback.service_unavailable");
  assert.equal(accountNotices()[0]?.textContent, reason);
  assert.ok(
    !document.querySelector(".feedback-notice-details"),
    "details must be collapsed",
  );
  assert.ok(
    screen.queryByRole("button", { name: "Technical details" }) === null,
  );
  // What the account is, not a result: it cannot be dismissed.
  assert.ok(
    screen.queryByRole("button", { name: "Dismiss this notice" }) === null,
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
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.equal(accountNotices()[0]?.textContent, reason);
  assert.equal(live.textContent, "");
});

test("a sign-in that fails with the reason already shown is read out once", async (ctx) => {
  const app = await setup(ctx);
  const user = await app.openAccount();
  await user.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  const reason = text("account.feedback.service_unavailable");
  const live = liveRegion();
  await waitFor(() =>
    assert.equal(
      live.textContent,
      text("account.sign_in_incomplete_because", { reason }),
    ),
  );
  assert.equal(app.controls.attempts, 1);
  assert.equal(accountNotices().length, 1);
  assert.match(
    accountNotices()[0].textContent,
    new RegExp(`^${text("account.sign_in_incomplete")}`),
  );
  assert.ok(accountNotices()[0].textContent.includes(reason));
  const announced = live.firstElementChild;
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.ok(
    live.firstElementChild === announced,
    "repeat must not replace announcement",
  );
  assert.equal(accountNotices().length, 1);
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
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  assert.equal(accountNotices().length, 0);
  assert.doesNotMatch(
    document.querySelector(".settings-page").textContent,
    /latest state.*loaded|sync failed|already succeeded/i,
  );
  await app.closeSettings();
  app.controls.failRead = false;
  fireEvent.click(screen.getByRole("button", { name: "Retry syncing" }));
  const reason = text("account.feedback.service_unavailable");
  await waitFor(() =>
    assert.equal(
      liveRegion().textContent,
      text("account.sign_in_incomplete_because", { reason }),
    ),
  );
  assert.ok(document.querySelector(".connection-notice") === null);
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  assert.equal(app.controls.attempts, 1);
  await app.openAccount();
  assert.ok(accountNotices()[0].textContent.includes(reason));
});

test("a successful snapshot cannot confirm a timed out account mutation or replay it", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => {
    throw new BridgeCommandTimeoutError("metawork.account.login", 10);
  };
  const reads = app.controls.reads;
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  // The outcome is unknown: the log says so; the account is read again.
  await waitFor(() => assert.ok(app.controls.reads > reads));
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.equal(accountNotices().length, 0);
  assert.equal(liveRegion().textContent, "");
  assert.equal(app.controls.attempts, 1);
});

test("after a command whose outcome is unknown, a sign-in the Host ends still shows and is read out", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => {
    throw new BridgeCommandTimeoutError("metawork.account.login", 10);
  };
  const reads = app.controls.reads;
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() => assert.ok(app.controls.reads > reads));
  app.snapshot.account.errorCode = "metask_unauthorized";
  app.snapshot.account.safeDiagnostic = "new safe rejection";
  await app.publish();
  const reason = text("account.error.metask_access");
  await waitFor(() => assert.equal(accountNotices()[0]?.textContent, reason));
  assert.equal(liveRegion().textContent, reason);
  assert.equal(app.controls.attempts, 1);
});

test("Account diagnostics follow the account's own as they change", async (ctx) => {
  const app = await setup(ctx);
  const user = await app.openAccount();
  app.snapshot.account.safeDiagnostic = "changed safe diagnostic";
  await app.publish();
  await user.click(screen.getByText("Account diagnostics"));
  await waitFor(() =>
    assert.equal(
      document.querySelector(".feedback-diagnostics pre")?.textContent,
      "changed safe diagnostic",
    ),
  );
  assert.equal(app.controls.attempts, 0);
});

test("a lost sync takes the sign-in notice's place under the input, and gives it back", async (ctx) => {
  const app = await setup(ctx);
  // The Metask model in use needs the account.
  Object.assign(app.snapshot.models, { availability: "needs_authentication" });
  Object.assign(app.snapshot.models.providers[0], {
    catalogState: "needs_authentication",
    models: [],
  });
  await app.publish();
  const signIn = () => document.querySelector(".composer-sign-in-notice");
  await waitFor(() =>
    assert.ok(
      signIn()?.textContent.includes(
        text("account.feedback.service_unavailable"),
      ),
    ),
  );
  app.controls.failRead = true;
  await app.publish();
  await waitFor(() => assert.ok(document.querySelector(".connection-notice")), {
    timeout: 7000,
  });
  assert.ok(signIn() === null);
  assert.ok(
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null,
  );
  app.controls.failRead = false;
  const retry = screen.getByRole("button", { name: "Retry syncing" });
  act(() => retry.focus());
  fireEvent.click(retry);
  await waitFor(() =>
    assert.ok(document.querySelector(".connection-notice") === null),
  );
  assert.ok(signIn());
  // The retry that had the focus is gone: the focus goes back to the input.
  await waitFor(() =>
    assert.ok(
      document.activeElement?.matches("textarea"),
      "removing the focused retry returns focus to the input",
    ),
  );
});

test("a refused command says nothing; the account shows where it stands", async (ctx) => {
  const app = await setup(ctx, "none");
  await app.openAccount();
  app.controls.invoke = () => ({
    accepted: false,
    errorCode: "invalid_state",
    attemptId: null,
  });
  const reads = app.controls.reads;
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  await waitFor(() => assert.ok(app.controls.reads > reads));
  await app.publish();
  await new Promise((resolve) => setTimeout(resolve, 75));
  assert.equal(accountNotices().length, 0);
  assert.equal(liveRegion().textContent, "");
  assert.equal(app.controls.attempts, 1);
});

test("a new authoritative recent result removes the old account error without declaring service recovery", async (ctx) => {
  const app = await setup(ctx);
  await app.openAccount();
  assert.equal(accountNotices().length, 1);
  app.snapshot.account.errorCode = "none";
  app.snapshot.account.safeDiagnostic = "";
  await app.publish();
  await waitFor(() =>
    assert.equal(accountNotices().length, 0, "account notice must be absent"),
  );
  assert.ok(
    !document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ),
    "global marker must be absent",
  );
  assert.equal(liveRegion().textContent, "");
});

test("security reset collapses the disclosure; a late accepted command cannot restore an old cycle", async (ctx) => {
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
  const reason = text("account.feedback.service_unavailable");
  await waitFor(() => assert.equal(accountNotices()[0]?.textContent, reason));
  assert.ok(
    !document.querySelector(".feedback-diagnostics[open]"),
    "details must be collapsed",
  );
  await act(async () =>
    resolve({ accepted: true, errorCode: "none", attemptId: "old" }),
  );
  assert.equal(accountNotices().length, 1);
  assert.equal(accountNotices()[0].textContent, reason);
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
      feedbackStore.get().announcement?.status.id !==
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
  // snapshot: what it says renders in the same commit as the snapshot.
  assert.deepEqual(observed, {
    revision: app.snapshot.revision,
    shown: false,
  });
});

test("the window reads out from the shell's root, with Settings open too, and the title bar holds no feedback", async (ctx) => {
  const app = await setup(ctx, "none");
  const live = liveRegion();
  assert.ok(live, "the live region is mounted from the start");
  assert.ok(live.parentElement.matches("main.app-window"));
  const noFeedback = () =>
    document.querySelector(
      ".window-titlebar :is(details, [role=alert], [role=status])",
    ) === null;
  assert.ok(noFeedback());
  await app.openAccount();
  assert.ok(liveRegion() === live, "the same region, not a new one");
  assert.ok(live.closest("[inert]") === null);
  assert.ok(noFeedback());
  // Metask ends the login while Settings is open: it is read out there.
  app.snapshot.account.errorCode = "metask_unauthorized";
  await app.publish();
  await waitFor(() =>
    assert.equal(live.textContent, text("account.error.metask_access")),
  );
  assert.ok(noFeedback());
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
