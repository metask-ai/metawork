import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useEffect } from "react";
import { createServer } from "vite";

import {
  snapshotSource,
  snapshotWriter,
} from "../frontend/src/stores/snapshot-writer.ts";
import { snapshotStore } from "../frontend/src/stores/snapshot.ts";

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

const { act, cleanup, render, renderHook } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { HostProvider, useHostClient, useHostConnection, useHostSession } =
  await vite.ssrLoadModule("/src/services/react/host.tsx");
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { initialViewScope } = await vite.ssrLoadModule(
  "/src/contracts/contracts.ts",
);

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function deferred() {
  let resolve;
  const promise = new Promise((done) => (resolve = done));
  return { promise, resolve };
}

/**
 * An AppConnection that never talks to a Host: each one started is kept, so
 * the test can raise its callbacks and answer its commands.
 */
function fakeConnections(ctx) {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async function () {
    this.stopped = true;
  });
  return connections;
}

/** The session hooks under a HostProvider with fake connections. */
function renderSession(ctx) {
  const connections = fakeConnections(ctx);
  const client = { name: "client" };
  const view = renderHook(
    () => ({
      session: useHostSession(),
      client: useHostClient(),
      connection: useHostConnection(),
    }),
    {
      wrapper: ({ children }) =>
        createElement(HostProvider, { client }, children),
    },
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  return { view, client, connections, raise };
}

test("the snapshot store holds what its writer accepted, until cleared", () => {
  const seen = [];
  const stop = snapshotStore.subscribe(() => seen.push(snapshotStore.get()));
  assert.equal(snapshotStore.get(), null);
  assert.equal(snapshotStore.get, snapshotSource.get);
  const first = { revision: "1" };
  snapshotWriter.accept(first);
  // The same value again is no change.
  snapshotWriter.accept(first);
  snapshotWriter.clear();
  stop();
  snapshotWriter.accept({ revision: "2" });
  assert.deepEqual(seen, [first, null]);
  snapshotWriter.clear();
  assert.equal(snapshotStore.get(), null);
});

test("Host hooks need a HostProvider", () => {
  const original = console.error;
  console.error = () => {};
  try {
    assert.throws(() => renderHook(() => useHostSession()), /HostProvider/);
  } finally {
    console.error = original;
  }
});

test("the session reports the connection and hands its events to one hub", async (ctx) => {
  const { view, client, connections, raise } = renderSession(ctx);
  assert.equal(view.result.current.client, client);
  assert.equal(connections.length, 1);
  let session = view.result.current.session;
  assert.deepEqual(
    [session.generation, session.ready, session.unavailable, session.retrying],
    ["0", false, true, false],
  );

  const events = [];
  const hub = {
    onSnapshot: (snapshot, generation) =>
      events.push(["snapshot", snapshot.revision, generation]),
    onStatus: (status) => events.push(["status", status.kind]),
    onGeneration: (generation) => events.push(["generation", generation]),
    onSecurityInvalidated: (epoch, generation) =>
      events.push(["security", epoch, generation]),
  };
  const remove = view.result.current.connection.listen(hub);
  await raise("onGeneration", "1");
  await raise("onSnapshot", { revision: "4" }, "1");
  await raise("onReady", true);
  await raise("onStatus", { kind: "recovering" });
  session = view.result.current.session;
  assert.deepEqual(
    [session.generation, session.ready, session.unavailable, session.retrying],
    ["1", true, false, true],
  );
  await raise("onStatus", { kind: "connected", recovered: true });
  await raise("onViewSyncFailed", true);
  session = view.result.current.session;
  assert.deepEqual(
    [session.ready, session.viewSyncFailed, session.unavailable],
    [true, true, true],
  );
  await raise("onSecurityInvalidated", "2", "1");
  remove();
  await raise("onSnapshot", { revision: "5" }, "1");
  assert.deepEqual(events, [
    ["generation", "1"],
    ["snapshot", "4", "1"],
    ["status", "recovering"],
    ["status", "connected"],
    ["security", "2", "1"],
  ]);

  // Unmounting stops the connection and its events reach no one.
  view.unmount();
  assert.equal(connections[0].stopped, true);
});

test("the view scope set before the connection exists is kept for it", async (ctx) => {
  const connections = fakeConnections(ctx);
  const scopes = [];
  ctx.mock.method(AppConnection.prototype, "setScope", function (scope) {
    scopes.push(scope);
    return Promise.resolve();
  });
  const scope = { ...initialViewScope, taskId: "7" };
  function Scope() {
    const connection = useHostConnection();
    // A child's effect runs before its provider's, as the App's does.
    useEffect(() => void connection.setScope(scope), [connection]);
    return null;
  }
  render(createElement(HostProvider, { client: {} }, createElement(Scope)));
  assert.equal(connections.length, 1);
  assert.deepEqual(scopes, [scope]);
});

test("refresh waits on the connection, and fails without one", async (ctx) => {
  const { view, connections } = renderSession(ctx);
  ctx.mock.method(AppConnection.prototype, "refresh", () =>
    Promise.resolve("refreshed"),
  );
  assert.equal(await view.result.current.session.refresh(), "refreshed");
  const { refresh } = view.result.current.session;
  view.unmount();
  assert.equal(connections[0].stopped, true);
  await assert.rejects(refresh(), /App connection is unavailable/);
});

test("retries run one at a time, and a stale one does nothing", async (ctx) => {
  const { view, raise } = renderSession(ctx);
  await raise("onGeneration", "1");
  const calls = [];
  const gates = [];
  ctx.mock.method(AppConnection.prototype, "retry", (options) => {
    calls.push(options.replaceConnection);
    const gate = deferred();
    gates.push(gate);
    return gate.promise;
  });
  const { retry } = view.result.current.session;

  // A retry for a generation already left behind does nothing.
  await retry({ replaceConnection: true, expectedGeneration: "0" });
  assert.deepEqual(calls, []);

  let first;
  let second;
  let third;
  await act(async () => {
    first = retry();
    second = retry();
    third = retry({ replaceConnection: true, expectedGeneration: "1" });
  });
  assert.deepEqual(calls, [false]);
  assert.equal(view.result.current.session.retrying, true);

  // The running retry did not replace the connection, so one that asks to
  // replace it runs once the first ends; the plain one just waits.
  await act(async () => {
    gates[0].resolve();
    await first;
    await second;
  });
  assert.deepEqual(calls, [false, true]);
  await act(async () => {
    gates[1].resolve();
    await third;
  });
  assert.deepEqual(calls, [false, true]);
  assert.equal(view.result.current.session.retrying, false);

  // A failed retry is the connection's to report.
  ctx.mock.method(AppConnection.prototype, "retry", () =>
    Promise.reject(new Error("unreachable")),
  );
  await act(() => retry());
  assert.equal(view.result.current.session.retrying, false);
});
