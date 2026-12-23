import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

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
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, renderHook } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { useHostCommandPending } = await vite.ssrLoadModule(
  "/src/services/react/host-command.ts",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { useAccountCommands } = await vite.ssrLoadModule(
  "/src/features/account/hooks.ts",
);
const { feedbackStore } = await vite.ssrLoadModule("/src/stores/feedback.ts");
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const { feedbackWriter } = await vite.ssrLoadModule(
  "/src/stores/feedback-writer.ts",
);
const { snapshotWriter } = await vite.ssrLoadModule(
  "/src/stores/snapshot-writer.ts",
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

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

/** A snapshot as far as the account reads it. */
function snapshotWith(account = {}) {
  return {
    account: {
      ...structuredClone(fixture.account),
      state: "signed_out",
      ...account,
    },
  };
}

const result = (key) => feedbackStore.get().entries[key];
const recharge = () => result("account:recharge:settings");
const accountPage = () => result("account:account_page");
const announced = () => feedbackStore.get().announcement?.status ?? null;

/**
 * useAccountCommands under a HostProvider whose AppConnection never talks to
 * a Host: the test raises its callbacks, accepts snapshots into the store
 * and answers each request. The session starts ready in generation "1",
 * security epoch "1". `refreshes` records each wait for a committed view,
 * with the sign-out result shown when it began.
 */
async function renderAccount(ctx) {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const refreshes = [];
  ctx.mock.method(AppConnection.prototype, "refresh", () => {
    const gate = deferred();
    refreshes.push({ ...gate, shown: result("account:logout")?.id ?? null });
    return gate.promise;
  });
  const sent = [];
  const client = {};
  for (const [namespace, names] of Object.entries({
    account: [
      "beginLogin",
      "retryRefresh",
      "refreshSummary",
      "logout",
      "cancelOperation",
      "openRecharge",
      "openAccountPage",
      "openMembership",
    ],
  })) {
    client[namespace] = {};
    for (const name of names)
      client[namespace][name] = (...values) => {
        const reply = deferred();
        sent.push({ name: `${namespace}.${name}`, values, reply });
        return reply.promise;
      };
  }
  let renders = 0;
  const view = renderHook(
    () => {
      renders++;
      return {
        account: useAccountCommands(feedbackWriter),
        busy: useHostCommandPending("account"),
        cancelBusy: useHostCommandPending("account.cancel"),
      };
    },
    {
      wrapper: ({ children }) =>
        createElement(
          I18nContext.Provider,
          {
            value: {
              locale: "en-US",
              setLocale() {},
              t: (id, values) => translate("en-US", id, values),
            },
          },
          createElement(HostProvider, { client }, children),
        ),
    },
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  // As the acceptance hub does on these events, the store is cleared too.
  const replace = (name, ...values) =>
    act(() => {
      connections.at(-1).callbacks[name](...values);
      snapshotWriter.clear();
    });
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return {
    view,
    raise,
    replace,
    refreshes,
    sent,
    renders: () => renders,
    accept: (snapshot) => act(() => snapshotWriter.accept(snapshot)),
  };
}

test("a sign-in the Host ended is read out as it is accepted, before any render; the first snapshot quietly", async (ctx) => {
  const app = await renderAccount(ctx);
  let seen;
  // The first snapshot of a generation restores what was: nothing is said.
  await app.accept(snapshotWith({ errorCode: "token_refresh_failed" }));
  assert.equal(announced(), null);
  await app.accept(snapshotWith({ state: "authenticated", errorCode: "none" }));
  await act(() => {
    const before = app.renders();
    snapshotWriter.accept(snapshotWith({ errorCode: "metask_unauthorized" }));
    // Inside the acceptance: no render has happened yet.
    seen = { id: announced()?.id, renders: app.renders() - before };
  });
  assert.deepEqual(seen, { id: "account.error.metask_access", renders: 0 });
  // The same reason in later snapshots is not read out again.
  const sequence = feedbackStore.get().announcement.sequence;
  await app.accept(snapshotWith({ errorCode: "metask_unauthorized" }));
  assert.equal(feedbackStore.get().announcement.sequence, sequence);
  // A renewal that failed while signed in says nothing.
  await app.accept(
    snapshotWith({
      state: "authenticated",
      errorCode: "metask_service_unavailable",
      unreachable: true,
    }),
  );
  assert.equal(feedbackStore.get().announcement.sequence, sequence);
  assert.deepEqual(
    Object.keys(feedbackStore.get().entries).filter((key) =>
      key.startsWith("account"),
    ),
    [],
  );
});

test("a cleared store ends the request it follows: the next snapshot is quiet, the old attempt says nothing", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.beginLogin());
  // A new generation or security epoch clears the store before its first.
  await act(() => snapshotWriter.clear());
  await app.accept(snapshotWith({ errorCode: "metask_service_unavailable" }));
  assert.equal(announced(), null);
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: "old",
    }),
  );
  // No committed view awaited for it, and its end is not this request's.
  assert.equal(app.refreshes.length, 0);
  await app.accept(
    snapshotWith({
      errorCode: "credential_store_write_denied",
      attempt: {
        id: "old",
        action: "begin_login",
        outcome: "failed",
        errorCode: "credential_store_write_denied",
        safeDiagnostic: "",
      },
    }),
  );
  assert.equal(announced(), null);
});

test("an operation holds `account` and a cancellation `account.cancel`, one of each at a time", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(
    snapshotWith({
      state: "authorizing",
      actions: { ...fixture.account.actions, cancel: true },
    }),
  );
  const { account } = app.view.result.current;
  await act(async () => account.beginLogin());
  assert.equal(app.view.result.current.busy, true);
  assert.equal(app.view.result.current.cancelBusy, false);
  // Another operation, the recharge page included, waits for this one.
  await act(async () => {
    account.logout();
    account.openRecharge();
  });
  assert.deepEqual(
    app.sent.map((request) => request.name),
    ["account.beginLogin"],
  );
  // A cancellation is sent while it is in flight, once.
  await act(async () => {
    app.view.result.current.account.cancel();
    app.view.result.current.account.cancel();
  });
  assert.deepEqual(
    app.sent.map((request) => request.name),
    ["account.beginLogin", "account.cancelOperation"],
  );
  assert.equal(app.view.result.current.cancelBusy, true);
  await act(async () =>
    app.sent[1].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: null,
    }),
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(app.view.result.current.cancelBusy, false);
  assert.equal(app.view.result.current.busy, true);
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: "login",
    }),
  );
  assert.equal(app.view.result.current.busy, false);
});

test("a cancellation is sent only while the account offers one", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.cancel());
  assert.deepEqual(app.sent, []);
});

test("nothing is sent while the session is unavailable", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(
    snapshotWith({ actions: { ...fixture.account.actions, cancel: true } }),
  );
  await app.raise("onReady", false);
  const { account } = app.view.result.current;
  await act(async () => {
    account.beginLogin();
    account.retryRefresh();
    account.refreshSummary();
    account.logout();
    account.cancel();
    account.openRecharge();
  });
  assert.deepEqual(app.sent, []);
  assert.deepEqual(
    Object.keys(feedbackStore.get().entries).filter((key) =>
      key.startsWith("account"),
    ),
    [],
  );
});

test("a new security epoch or generation frees both keys at once; an older reply releases nothing newer", async (ctx) => {
  const app = await renderAccount(ctx);
  const authorizing = snapshotWith({
    state: "authorizing",
    actions: { ...fixture.account.actions, cancel: true },
  });
  await app.accept(authorizing);
  await act(async () => {
    app.view.result.current.account.beginLogin();
    app.view.result.current.account.cancel();
  });
  assert.equal(app.view.result.current.busy, true);
  assert.equal(app.view.result.current.cancelBusy, true);
  await app.replace("onSecurityInvalidated", "2", "1");
  assert.equal(app.view.result.current.busy, false);
  assert.equal(app.view.result.current.cancelBusy, false);
  await app.accept(authorizing);
  await act(async () => app.view.result.current.account.beginLogin());
  assert.equal(app.view.result.current.busy, true);
  for (const request of app.sent.slice(0, 2))
    await act(async () =>
      request.reply.resolve({
        accepted: true,
        errorCode: "none",
        attemptId: "old",
      }),
    );
  assert.equal(app.view.result.current.busy, true);
  assert.equal(app.refreshes.length, 0);
  await app.replace("onGeneration", "2");
  assert.equal(app.view.result.current.busy, false);
});

test("an accepted sign-out shows its result by its control once its attempt ends", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith({ state: "authenticated", errorCode: "none" }));
  await act(async () => app.view.result.current.account.logout());
  // Pending, quietly: the busy control says it is underway.
  assert.equal(result("account:logout")?.tone, "quiet");
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: "logout",
    }),
  );
  assert.equal(app.refreshes.length, 1);
  await act(() =>
    snapshotWriter.accept(
      snapshotWith({
        errorCode: "credential_store_delete_failed",
        safeDiagnostic: "delete trace",
        attempt: {
          id: "logout",
          action: "logout",
          outcome: "failed",
          errorCode: "credential_store_delete_failed",
          safeDiagnostic: "delete trace",
        },
      }),
    ),
  );
  assert.equal(
    result("account:logout")?.id,
    "account.feedback.credential_delete",
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(app.view.result.current.busy, false);
  // A sign-out is not a sign-in that failed: nothing is read out for it
  // outside Account settings.
  assert.equal(announced(), null);
});

test("a failed sign-in of the person's is read out once with its reason", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.beginLogin());
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: "login",
    }),
  );
  await act(async () => app.refreshes[0].resolve());
  assert.equal(announced(), null);
  const failed = snapshotWith({
    errorCode: "oauth_callback_rejected",
    attempt: {
      id: "login",
      action: "begin_login",
      outcome: "failed",
      errorCode: "oauth_callback_rejected",
      safeDiagnostic: "",
    },
  });
  await app.accept(failed);
  assert.equal(announced()?.id, "account.sign_in_incomplete_because");
  assert.equal(
    announced()?.values.reason,
    translate("en-US", "account.error.authorization"),
  );
  const sequence = feedbackStore.get().announcement.sequence;
  await app.accept(failed);
  assert.equal(feedbackStore.get().announcement.sequence, sequence);
  // Nothing is kept for it: the account itself says why it is signed out.
  assert.equal(result("account:logout"), undefined);
});

test("a refused command says nothing and awaits its committed view", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.logout());
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: false,
      errorCode: "generation_mismatch",
      attemptId: null,
    }),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(result("account:logout"), undefined);
  assert.equal(app.view.result.current.busy, true);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(result("account:logout"), undefined);
  assert.equal(announced(), null);
  assert.equal(app.view.result.current.busy, false);
});

test("a command whose outcome is unknown goes to the log, not the window", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.retryRefresh());
  await act(async () => app.sent[0].reply.reject(new Error("timed out")));
  assert.equal(app.refreshes.length, 1);
  assert.equal(result("account:retry_refresh"), undefined);
  assert.equal(app.view.result.current.busy, true);
  // A refresh that fails is the connection's to report.
  await act(async () => app.refreshes[0].reject(new Error("sync failed")));
  assert.equal(result("account:retry_refresh"), undefined);
  assert.equal(announced(), null);
  assert.equal(app.view.result.current.busy, false);
});

test("the recharge page reports only a failure to open, where it was asked for, and awaits no committed view", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.openRecharge());
  assert.equal(recharge()?.tone, "quiet");
  assert.equal(app.view.result.current.busy, true);
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: false,
      errorCode: "none",
      attemptId: null,
    }),
  );
  assert.equal(recharge()?.id, "account.recharge_open_failed");
  assert.deepEqual(recharge()?.audience, { scope: "account" });
  assert.equal(app.view.result.current.busy, false);
  await act(async () => app.view.result.current.account.openRecharge());
  await act(async () =>
    app.sent[1].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: null,
    }),
  );
  assert.equal(recharge(), undefined);
  // From a Run's card, the result is that card's.
  await act(async () =>
    app.view.result.current.account.openRecharge({
      taskId: "task-1",
      runId: "run-2",
    }),
  );
  await act(async () => app.sent[2].reply.reject(new Error("not opened")));
  const card = result("account:page:run:run-2");
  assert.equal(card?.id, "account.recharge_open_failed");
  assert.deepEqual(card?.audience, { scope: "task", taskId: "task-1" });
  assert.equal(recharge(), undefined);
  assert.equal(app.refreshes.length, 0);
});

test("the account page opens through the Host and reports only a failure to open", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.openAccountPage());
  assert.equal(app.sent[0].name, "account.openAccountPage");
  assert.deepEqual(app.sent[0].values, []);
  assert.equal(accountPage()?.tone, "quiet");
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: false,
      errorCode: "account_operation_failed",
      attemptId: null,
    }),
  );
  assert.equal(accountPage()?.id, "account.account_page_open_failed");
  assert.equal(recharge(), undefined);
  await act(async () => app.view.result.current.account.openAccountPage());
  await act(async () =>
    app.sent[1].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: null,
    }),
  );
  assert.equal(accountPage(), undefined);
  // Opening a page changes nothing in the account: no view is awaited.
  assert.equal(app.refreshes.length, 0);
});

test("the membership page opens through the Host and answers where it was asked for", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  const refused = {
    accepted: false,
    errorCode: "account_operation_failed",
    attemptId: null,
  };
  // From the model menu, the result shows with the Composer.
  await act(async () => app.view.result.current.account.openMembership());
  assert.equal(app.sent[0].name, "account.openMembership");
  assert.deepEqual(app.sent[0].values, []);
  assert.equal(app.view.result.current.busy, true);
  await act(async () => app.sent[0].reply.resolve(refused));
  const menu = result("account:membership:model-menu");
  assert.equal(menu?.id, "account.membership_open_failed");
  assert.deepEqual(menu?.audience, { scope: "execution" });
  assert.equal(app.view.result.current.busy, false);
  await act(async () => app.view.result.current.account.openMembership());
  await act(async () =>
    app.sent[1].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: null,
    }),
  );
  assert.equal(result("account:membership:model-menu"), undefined);
  // From a Run's card, the result is that card's.
  await act(async () =>
    app.view.result.current.account.openMembership({
      taskId: "task-1",
      runId: "run-2",
    }),
  );
  await act(async () => app.sent[2].reply.resolve(refused));
  const card = result("account:page:run:run-2");
  assert.equal(card?.id, "account.membership_open_failed");
  assert.deepEqual(card?.audience, { scope: "task", taskId: "task-1" });
  assert.equal(result("account:membership:model-menu"), undefined);
  assert.equal(app.refreshes.length, 0);
});
