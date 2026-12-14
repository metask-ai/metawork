import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import {
  beginPending,
  endPending,
  isPending,
  noPending,
} from "../frontend/src/services/react/pending-registry.ts";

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
const { HostProvider, useHostSession } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { useHostCommand, useHostCommandPending, useHostCommandsPending } =
  await vite.ssrLoadModule("/src/services/react/host-command.ts");
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { settledValue, isStaleHostCommand } = await vite.ssrLoadModule(
  "/src/services/react/settled-value.ts",
);

test.afterEach(() => cleanup());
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

/**
 * Hooks under a HostProvider whose AppConnection never talks to a Host: the
 * test raises its callbacks. The session starts ready in generation "1",
 * security epoch "1"; `refreshes` records each wait for a committed view.
 */
async function renderCommands(ctx, hook, { feedback } = {}) {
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
  const view = renderHook(hook, {
    wrapper: ({ children }) =>
      createElement(HostProvider, { client: {}, feedback }, children),
  });
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return { view, raise, refreshes };
}

/** A command bar port that records what it was asked. */
function recordingPort() {
  const calls = [];
  return {
    calls,
    port: {
      begin(source, audience) {
        calls.push(["begin", source, audience.scope]);
        return (status, securityEpoch) =>
          calls.push(["settle", source, status, securityEpoch]);
      },
    },
  };
}

test("the pending registry counts by key and generation", () => {
  let entries = beginPending(noPending, "1", "task:a");
  entries = beginPending(entries, "1", "task:a");
  assert.equal(isPending(entries, "1", "task:a"), true);
  assert.equal(isPending(entries, "2", "task:a"), false);
  assert.equal(isPending(entries, "1", "task:b"), false);
  entries = endPending(entries, "1", "task:a");
  assert.equal(isPending(entries, "1", "task:a"), true);
  entries = endPending(entries, "1", "task:a");
  assert.equal(isPending(entries, "1", "task:a"), false);
  assert.equal(entries.size, 0);
  // Ending what is not there changes nothing.
  assert.equal(endPending(entries, "1", "task:a"), entries);
  // A key that reads like another's generation stays apart from it.
  const odd = beginPending(noPending, "1:task", "a");
  assert.equal(isPending(odd, "1", "task:a"), false);
});

test("an entry fenced by a security epoch counts only in that epoch", () => {
  let entries = beginPending(noPending, "1", "account", "1");
  // Its generation and epoch, asked for, count it; another epoch does not.
  assert.equal(isPending(entries, "1", "account", "1"), true);
  assert.equal(isPending(entries, "1", "account", "2"), false);
  assert.equal(isPending(entries, "2", "account", "1"), false);
  // Asked without an epoch, only entries fenced by their generation count.
  assert.equal(isPending(entries, "1", "account"), false);
  // One fenced by its generation alone counts in any epoch of it.
  entries = beginPending(entries, "1", "account.cancel");
  assert.equal(isPending(entries, "1", "account.cancel", "2"), true);
  assert.equal(isPending(entries, "1", "account.cancel"), true);
  // Each ends its own entry.
  entries = endPending(entries, "1", "account", "2");
  assert.equal(isPending(entries, "1", "account", "1"), true);
  entries = endPending(entries, "1", "account", "1");
  entries = endPending(entries, "1", "account.cancel");
  assert.equal(entries.size, 0);
});

test("a call fenced by the security epoch is stale once it moves, and what it holds ends at once", async (ctx) => {
  const { view, raise, refreshes } = await renderCommands(ctx, () => ({
    command: useHostCommand({
      exclusive: true,
      refresh: true,
      fence: "securityEpoch",
    }),
    shared: useHostCommandPending("account"),
  }));
  const old = deferred();
  let oldOutcome;
  await act(async () => {
    oldOutcome = view.result.current.command.run(() => old.promise, {
      key: "account",
    });
  });
  assert.equal(view.result.current.command.pending, true);
  assert.equal(view.result.current.shared, true);
  await raise("onSecurityInvalidated", "2", "1");
  // The new epoch starts with nothing in flight, before the old call ends.
  assert.equal(view.result.current.command.pending, false);
  assert.equal(view.result.current.shared, false);
  // So the key holds no new call back.
  const next = deferred();
  let nextOutcome;
  await act(async () => {
    nextOutcome = view.result.current.command.run(() => next.promise, {
      key: "account",
    });
  });
  assert.equal(view.result.current.shared, true);
  // The old call's end neither shows nor releases the new one.
  await act(async () => old.resolve("old"));
  assert.deepEqual(await oldOutcome, { kind: "stale" });
  assert.equal(refreshes.length, 0);
  assert.equal(view.result.current.command.pending, true);
  assert.equal(view.result.current.shared, true);
  await act(async () => next.resolve("new"));
  await act(async () => refreshes[0].resolve());
  assert.deepEqual(await nextOutcome, { kind: "settled", value: "new" });
  assert.equal(view.result.current.shared, false);
});

test("a call fenced by its generation alone outlives a security epoch", async (ctx) => {
  const { view, raise } = await renderCommands(ctx, () => ({
    command: useHostCommand({ exclusive: true }),
    shared: useHostCommandPending("models.configuration"),
  }));
  const reply = deferred();
  let outcome;
  await act(async () => {
    outcome = view.result.current.command.run(() => reply.promise, {
      key: "models.configuration",
    });
  });
  await raise("onSecurityInvalidated", "2", "1");
  assert.equal(view.result.current.command.pending, true);
  assert.equal(view.result.current.shared, true);
  assert.deepEqual(
    await view.result.current.command.run(async () => "again", {
      key: "models.configuration",
    }),
    { kind: "busy" },
  );
  await act(async () => reply.resolve("done"));
  assert.deepEqual(await outcome, { kind: "settled", value: "done" });
  assert.equal(view.result.current.shared, false);
});

test("a view asks about the keys it renders: each in flight in this generation, and this security epoch for a call fenced by it", async (ctx) => {
  const { view, raise } = await renderCommands(ctx, () => ({
    task: useHostCommand(),
    account: useHostCommand({ fence: "securityEpoch" }),
    pending: useHostCommandsPending(),
  }));
  const before = view.result.current.pending;
  assert.equal(before("task:a"), false);
  const task = deferred();
  const account = deferred();
  await act(async () => {
    view.result.current.task.run(() => task.promise, { key: "task:a" });
    view.result.current.account.run(() => account.promise, {
      key: "account",
    });
  });
  // A new test for what is now in flight; the old one keeps its answers.
  assert.notEqual(view.result.current.pending, before);
  assert.equal(view.result.current.pending("task:a"), true);
  assert.equal(view.result.current.pending("task:b"), false);
  assert.equal(view.result.current.pending("account"), true);
  // A new security epoch ends what it fences, and only that.
  await raise("onSecurityInvalidated", "2", "1");
  assert.equal(view.result.current.pending("account"), false);
  assert.equal(view.result.current.pending("task:a"), true);
  // A new generation ends the rest.
  await raise("onGeneration", "2");
  assert.equal(view.result.current.pending("task:a"), false);
  await act(async () => {
    task.resolve();
    account.resolve();
  });
});

test("a view's test of the registry stays the same function while nothing it answers for changes", async (ctx) => {
  const { view } = await renderCommands(ctx, () => ({
    pending: useHostCommandsPending(),
  }));
  const first = view.result.current.pending;
  // A render for nothing the registry, the generation or the security
  // epoch tell: a memoized reader of the test does not render again.
  view.rerender();
  view.rerender();
  assert.equal(view.result.current.pending, first);
});

test("a command settles with its result, pending meanwhile, called at once", async (ctx) => {
  const { view } = await renderCommands(ctx, () => useHostCommand());
  const reply = deferred();
  let called = 0;
  let outcome;
  await act(async () => {
    outcome = view.result.current.run(() => {
      called++;
      return reply.promise;
    });
  });
  assert.equal(called, 1);
  assert.equal(view.result.current.pending, true);
  await act(async () => reply.resolve("done"));
  assert.deepEqual(await outcome, { kind: "settled", value: "done" });
  assert.equal(view.result.current.pending, false);
});

test("an unavailable session runs nothing", async (ctx) => {
  const { port, calls } = recordingPort();
  const { view, raise } = await renderCommands(ctx, () => useHostCommand(), {
    feedback: port,
  });
  await raise("onViewSyncFailed", true);
  let called = false;
  const outcome = await view.result.current.run(
    async () => {
      called = true;
    },
    {
      feedback: {
        source: "x",
        audience: { scope: "task" },
        settle: () => null,
      },
    },
  );
  assert.deepEqual(outcome, { kind: "unavailable" });
  assert.equal(called, false);
  assert.deepEqual(calls, []);
});

test("a result from an older generation is stale, and its pending is gone at once", async (ctx) => {
  const { port, calls } = recordingPort();
  const { view, raise, refreshes } = await renderCommands(
    ctx,
    () => ({
      command: useHostCommand({ refresh: true }),
      shared: useHostCommandPending("task:a"),
    }),
    { feedback: port },
  );
  const reply = deferred();
  let outcome;
  await act(async () => {
    outcome = view.result.current.command.run(() => reply.promise, {
      key: "task:a",
      feedback: {
        source: "task-archive:a",
        audience: { scope: "task", taskId: "a" },
        settle: () => ({ id: "failed" }),
      },
    });
  });
  assert.equal(view.result.current.command.pending, true);
  assert.equal(view.result.current.shared, true);
  await raise("onGeneration", "2");
  // The new generation starts with nothing pending, before the old call ends.
  assert.equal(view.result.current.command.pending, false);
  assert.equal(view.result.current.shared, false);
  await act(async () => reply.resolve("done"));
  // A stale result waits for no committed view.
  assert.equal(refreshes.length, 0);
  assert.deepEqual(await outcome, { kind: "stale" });
  // Begun, never settled: the generation change reset the feedback.
  assert.deepEqual(calls, [["begin", "task-archive:a", "task"]]);
});

test("a view awaits a command's value or error, and a stale result rejects by name", async (ctx) => {
  const { view, raise } = await renderCommands(ctx, () => useHostCommand());
  // What settledValue gave, taken at once, so no rejection goes unhandled.
  const settle = (call) =>
    settledValue(view.result.current.run(call)).then(
      (value) => ({ value }),
      (error) => ({ error }),
    );
  let result;
  await act(async () => {
    result = settle(async () => "done");
  });
  assert.deepEqual(await result, { value: "done" });
  const refused = new Error("refused");
  await act(async () => {
    result = settle(async () => {
      throw refused;
    });
  });
  assert.equal((await result).error, refused);
  assert.equal(isStaleHostCommand(refused), false);

  const reply = deferred();
  await act(async () => {
    result = settle(() => reply.promise);
  });
  await raise("onGeneration", "2");
  await act(async () => reply.resolve("late"));
  // Rejected, never left pending: the view's cleanup runs on it.
  const { error } = await Promise.race([
    result,
    new Promise((done) =>
      setTimeout(() => done({ error: "still pending" }), 1000),
    ),
  ]);
  assert.equal(isStaleHostCommand(error), true);
  assert.equal(error.name, "StaleHostCommandError");

  await raise("onViewSyncFailed", true);
  await act(async () => {
    result = settle(async () => "not sent");
  });
  const unavailable = await result;
  assert.ok("error" in unavailable);
  assert.equal(isStaleHostCommand(unavailable.error), false);
});

test("exclusive returns busy while one is in flight in this generation", async (ctx) => {
  const { view, raise } = await renderCommands(ctx, () =>
    useHostCommand({ exclusive: true }),
  );
  const first = deferred();
  let firstOutcome;
  await act(async () => {
    firstOutcome = view.result.current.run(() => first.promise);
  });
  let called = false;
  const busy = await view.result.current.run(async () => {
    called = true;
  });
  assert.deepEqual(busy, { kind: "busy" });
  assert.equal(called, false);
  // The older generation's call no longer holds this one back.
  await raise("onGeneration", "2");
  await raise("onReady", true);
  let second;
  await act(async () => {
    second = view.result.current.run(async () => "again");
  });
  assert.deepEqual(await second, { kind: "settled", value: "again" });
  await act(async () => first.resolve("late"));
  assert.deepEqual(await firstOutcome, { kind: "stale" });
});

test("a key is shared: another instance is busy on it, and anyone observes it", async (ctx) => {
  const { view } = await renderCommands(ctx, () => ({
    owner: useHostCommand({ exclusive: true }),
    other: useHostCommand({ exclusive: true }),
    observed: useHostCommandPending("models.configuration"),
    unrelated: useHostCommandPending("workspace.choose"),
  }));
  const reply = deferred();
  let outcome;
  await act(async () => {
    outcome = view.result.current.owner.run(() => reply.promise, {
      key: "models.configuration",
    });
  });
  assert.equal(view.result.current.observed, true);
  assert.equal(view.result.current.unrelated, false);
  assert.deepEqual(
    await view.result.current.other.run(async () => "x", {
      key: "models.configuration",
    }),
    { kind: "busy" },
  );
  // Without the key, the other instance has nothing in flight.
  let free;
  await act(async () => {
    free = view.result.current.other.run(async () => "free");
  });
  assert.deepEqual(await free, { kind: "settled", value: "free" });
  await act(async () => reply.resolve("done"));
  assert.deepEqual(await outcome, { kind: "settled", value: "done" });
  assert.equal(view.result.current.observed, false);
});

test("refresh waits for the committed view in the same generation", async (ctx) => {
  const { view, raise, refreshes } = await renderCommands(ctx, () =>
    useHostCommand({ refresh: (value) => value === "changed" }),
  );
  // Not wanted: no refresh.
  let outcome;
  await act(async () => {
    outcome = view.result.current.run(async () => "unchanged");
  });
  assert.deepEqual(await outcome, { kind: "settled", value: "unchanged" });
  assert.equal(refreshes.length, 0);

  // Wanted: settles once the view is committed; a failed refresh is the
  // connection's to report.
  let settled = false;
  await act(async () => {
    outcome = view.result.current.run(async () => "changed");
    void outcome.then(() => (settled = true));
  });
  assert.equal(refreshes.length, 1);
  assert.equal(settled, false);
  assert.equal(view.result.current.pending, true);
  await act(async () => refreshes[0].reject(new Error("view failed")));
  assert.deepEqual(await outcome, { kind: "settled", value: "changed" });

  // A generation change while it waits makes it stale.
  await act(async () => {
    outcome = view.result.current.run(async () => "changed");
  });
  await raise("onGeneration", "2");
  await act(async () => refreshes[1].resolve());
  assert.deepEqual(await outcome, { kind: "stale" });
});

test("a failure is passed on, refreshed when asked, with the security epoch it saw", async (ctx) => {
  const { port, calls } = recordingPort();
  const { view, raise, refreshes } = await renderCommands(
    ctx,
    () => useHostCommand({ refreshOnError: true }),
    { feedback: port },
  );
  const error = new Error("HostRejected");
  const results = [];
  const feedback = {
    source: "task-pin:a",
    audience: { scope: "task", taskId: "a" },
    settle: (result) => {
      results.push(result);
      return { id: "task.pin_failed" };
    },
  };
  let outcome;
  await act(async () => {
    outcome = view.result.current.run(() => Promise.reject(error), {
      feedback,
    });
  });
  assert.equal(refreshes.length, 1);
  await act(async () => refreshes[0].resolve());
  assert.deepEqual(await outcome, {
    kind: "failed",
    error,
    securityEpochChanged: false,
  });

  const reply = deferred();
  await act(async () => {
    outcome = view.result.current.run(() => reply.promise, { feedback });
  });
  await raise("onSecurityInvalidated", "2", "1");
  await act(async () => reply.reject(error));
  await act(async () => refreshes[1].resolve());
  assert.deepEqual(await outcome, {
    kind: "failed",
    error,
    securityEpochChanged: true,
  });
  assert.deepEqual(results, [
    { kind: "failed", error, securityEpochChanged: false },
    { kind: "failed", error, securityEpochChanged: true },
  ]);
  // Each result settles the feedback it began, naming the epoch it began in.
  assert.deepEqual(calls, [
    ["begin", "task-pin:a", "task"],
    ["settle", "task-pin:a", { id: "task.pin_failed" }, "1"],
    ["begin", "task-pin:a", "task"],
    ["settle", "task-pin:a", { id: "task.pin_failed" }, "1"],
  ]);
});

test("feedback asked for without a port shows nothing; busy never begins it", async (ctx) => {
  const { view } = await renderCommands(ctx, () =>
    useHostCommand({ exclusive: true }),
  );
  let settles = 0;
  const feedback = {
    source: "x",
    audience: { scope: "execution" },
    settle: () => {
      settles++;
      return null;
    },
  };
  let outcome;
  await act(async () => {
    outcome = view.result.current.run(async () => "ok", { feedback });
  });
  assert.deepEqual(await outcome, { kind: "settled", value: "ok" });
  assert.equal(settles, 0);

  const { port, calls } = recordingPort();
  cleanup();
  const ported = await renderCommands(
    ctx,
    () => useHostCommand({ exclusive: true }),
    { feedback: port },
  );
  const reply = deferred();
  await act(async () => {
    outcome = ported.view.result.current.run(() => reply.promise, {
      feedback,
    });
  });
  assert.deepEqual(
    await ported.view.result.current.run(async () => "x", { feedback }),
    { kind: "busy" },
  );
  await act(async () => reply.resolve("ok"));
  await outcome;
  assert.deepEqual(calls, [
    ["begin", "x", "execution"],
    ["settle", "x", null, "1"],
  ]);
});

test("after unmount a running command still ends its registry entry and feedback", async (ctx) => {
  const { port, calls } = recordingPort();
  let observed;
  const { view } = await renderCommands(
    ctx,
    () => {
      observed = useHostCommandPending("account");
      return useHostCommand();
    },
    { feedback: port },
  );
  const reply = deferred();
  let outcome;
  await act(async () => {
    outcome = view.result.current.run(() => reply.promise, {
      key: "account",
      feedback: {
        source: "account:operation",
        audience: { scope: "account" },
        settle: () => null,
      },
    });
  });
  assert.equal(observed, true);
  const { run } = view.result.current;
  view.unmount();
  await act(async () => reply.resolve("ok"));
  assert.deepEqual(await outcome, { kind: "settled", value: "ok" });
  assert.deepEqual(calls.at(-1), ["settle", "account:operation", null, "1"]);
  assert.equal(typeof run, "function");
});

test("the session reports its security epoch, reset by a new generation", async (ctx) => {
  const { view, raise } = await renderCommands(ctx, () => useHostSession());
  assert.equal(view.result.current.securityEpoch, "1");
  await raise("onSecurityInvalidated", "3", "1");
  assert.equal(view.result.current.securityEpoch, "3");
  // One raised for a generation already left behind changes nothing.
  await raise("onSecurityInvalidated", "4", "0");
  assert.equal(view.result.current.securityEpoch, "3");
  await raise("onGeneration", "2");
  assert.equal(view.result.current.securityEpoch, "0");
});
