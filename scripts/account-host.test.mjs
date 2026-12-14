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
const { useAccountCommands, useUpdateControls } = await vite.ssrLoadModule(
  "/src/features/account/hooks.ts",
);
const { feedbackStore } = await vite.ssrLoadModule("/src/stores/feedback.ts");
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

const operation = () => feedbackStore.get().entries["account:operation"];
const recharge = () => feedbackStore.get().entries["account:recharge"];

/**
 * useAccountCommands under a HostProvider whose AppConnection never talks to
 * a Host: the test raises its callbacks, accepts snapshots into the store
 * and answers each request. The session starts ready in generation "1",
 * security epoch "1". `refreshes` records each wait for a committed view,
 * with the account feedback shown when it began.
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
    refreshes.push({ ...gate, shown: operation()?.id ?? null });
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
    ],
    updates: [
      "check",
      "openDownload",
      "prepareInstall",
      "cancelInstall",
      "restartToInstall",
      "openWebsite",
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
        account: useAccountCommands(feedbackWriter.update),
        updates: useUpdateControls(),
        busy: useHostCommandPending("account"),
        cancelBusy: useHostCommandPending("account.cancel"),
      };
    },
    {
      wrapper: ({ children }) =>
        createElement(HostProvider, { client }, children),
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

test("a snapshot is observed as it is accepted, before any render; the first one quietly", async (ctx) => {
  const app = await renderAccount(ctx);
  let seen;
  await act(() => {
    const before = app.renders();
    snapshotWriter.accept(
      snapshotWith({ errorCode: "metask_service_unavailable" }),
    );
    // Inside the acceptance: no render has happened yet.
    seen = { entry: operation()?.id, renders: app.renders() - before };
  });
  assert.deepEqual(seen, {
    entry: "account.feedback.service_unavailable",
    renders: 0,
  });
  // The first snapshot is observed without being announced.
  assert.equal(feedbackStore.get().announcement, null);
  await act(() => {
    snapshotWriter.accept(snapshotWith({ errorCode: "metask_rate_limited" }));
    seen = feedbackStore.get().announcement?.status.id;
  });
  assert.equal(seen, "account.feedback.rate_limited");
});

test("a cleared store ends the request it follows: the next snapshot is quiet, the old reply shows nothing", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.beginLogin());
  assert.equal(operation()?.id, "account.feedback.sending");
  const sending = operation();
  // A new generation or security epoch clears the store before its first.
  await act(() => snapshotWriter.clear());
  await app.accept(snapshotWith({ errorCode: "metask_service_unavailable" }));
  assert.equal(operation()?.id, "account.feedback.service_unavailable");
  assert.equal(feedbackStore.get().announcement, null);
  const observed = operation();
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: "old",
    }),
  );
  // No "request received", no committed view awaited for it.
  assert.equal(operation(), observed);
  assert.notEqual(operation(), sending);
  assert.equal(app.refreshes.length, 0);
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
  assert.equal(operation(), undefined);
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

test("an accepted command shows it was received before awaiting its committed view, then the attempt's result", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.retryRefresh());
  assert.equal(operation()?.id, "account.feedback.sending");
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: "retry",
    }),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(app.refreshes[0].shown, "account.feedback.received");
  await act(() =>
    snapshotWriter.accept(
      snapshotWith({
        errorCode: "metask_service_unavailable",
        attempt: {
          id: "retry",
          action: "retry_refresh",
          outcome: "failed",
          errorCode: "metask_service_unavailable",
          safeDiagnostic: "",
        },
      }),
    ),
  );
  // Still awaiting its committed view: the attempt's result waits for it.
  assert.equal(operation()?.id, "account.feedback.received");
  await act(async () => app.refreshes[0].resolve());
  assert.equal(operation()?.id, "account.feedback.service_unavailable");
  assert.equal(
    feedbackStore.get().announcement?.status.id,
    "account.feedback.service_unavailable",
  );
  assert.equal(app.view.result.current.busy, false);
});

test("a rejected command awaits its committed view, then says so", async (ctx) => {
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
  assert.equal(app.refreshes[0].shown, "account.feedback.sending");
  assert.equal(app.view.result.current.busy, true);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(operation()?.id, "account.options_updated");
  assert.equal(app.view.result.current.busy, false);
});

test("a command that fails says its outcome is unknown before awaiting the committed view", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  await act(async () => app.view.result.current.account.refreshSummary());
  await act(async () => app.sent[0].reply.reject(new Error("timed out")));
  assert.equal(app.refreshes.length, 1);
  assert.equal(app.refreshes[0].shown, "account.feedback.unknown");
  assert.equal(app.view.result.current.busy, true);
  // A refresh that fails is the connection's to report.
  await act(async () => app.refreshes[0].reject(new Error("sync failed")));
  assert.equal(operation()?.id, "account.feedback.unknown");
  assert.equal(app.view.result.current.busy, false);
});

test("the recharge page reports only a failure to open, and awaits no committed view", async (ctx) => {
  const app = await renderAccount(ctx);
  await app.accept(snapshotWith());
  let opening;
  await act(async () => {
    opening = app.view.result.current.account.openRecharge();
  });
  assert.equal(recharge()?.id, "account.feedback.sending");
  assert.equal(app.view.result.current.busy, true);
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: false,
      errorCode: "none",
      attemptId: null,
    }),
  );
  assert.equal(await opening, false);
  assert.equal(recharge()?.id, "account.recharge_open_failed");
  assert.equal(app.view.result.current.busy, false);
  await act(async () => {
    opening = app.view.result.current.account.openRecharge();
  });
  await act(async () =>
    app.sent[1].reply.resolve({
      accepted: true,
      errorCode: "none",
      attemptId: null,
    }),
  );
  assert.equal(await opening, true);
  assert.equal(recharge(), undefined);
  assert.equal(app.refreshes.length, 0);
});

test("each update command but the website awaits the committed view; a failed one fails the action", async (ctx) => {
  const app = await renderAccount(ctx);
  assert.equal(app.view.result.current.updates.disabled, false);
  assert.equal(app.view.result.current.updates.generation, "1");
  const updates = app.view.result.current.updates;
  const commands = [
    ["check", [], "updates.check"],
    ["download", ["0.4.0"], "updates.openDownload"],
    ["install", ["0.4.0"], "updates.prepareInstall"],
    ["cancel", ["0.4.0"], "updates.cancelInstall"],
    ["restart", ["0.4.0"], "updates.restartToInstall"],
  ];
  for (const [index, [action, values, request]] of commands.entries()) {
    let result;
    await act(async () => {
      result = updates[action](...values);
    });
    assert.equal(app.sent[index].name, request);
    assert.deepEqual(app.sent[index].values, values);
    await act(async () =>
      app.sent[index].reply.resolve({ outcome: "accepted" }),
    );
    assert.equal(app.refreshes.length, index + 1);
    await act(async () => app.refreshes[index].resolve());
    assert.equal(await result, true);
  }
  let refused;
  await act(async () => {
    // Taken at once, so its rejection is handled.
    refused = updates.check().then(
      () => "resolved",
      (error) => error,
    );
  });
  await act(async () => app.sent.at(-1).reply.resolve({ outcome: "stale" }));
  const failure = new Error("sync failed");
  await act(async () => app.refreshes.at(-1).reject(failure));
  assert.equal(await refused, failure);
  let website;
  const refreshesBefore = app.refreshes.length;
  await act(async () => {
    website = updates.website();
  });
  assert.equal(app.sent.at(-1).name, "updates.openWebsite");
  await act(async () => app.sent.at(-1).reply.resolve({ outcome: "opened" }));
  // Opening the website awaits no committed view.
  assert.equal(app.refreshes.length, refreshesBefore);
  assert.equal(await website, true);
  await app.raise("onReady", false);
  assert.equal(app.view.result.current.updates.disabled, true);
  await app.raise("onGeneration", "2");
  assert.equal(app.view.result.current.updates.generation, "2");
});
