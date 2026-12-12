import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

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
const { useHostRead } = await vite.ssrLoadModule(
  "/src/services/react/host-read.ts",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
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
 * A Host that answers each read when the test says: `reads` lists every read
 * with its fence and its reply, `releases` every release.
 */
function fakeHost() {
  const reads = [];
  const releases = [];
  return {
    reads,
    releases,
    read: (key) => (fence) => {
      const reply = deferred();
      reads.push({ key, fence, reply });
      return reply.promise;
    },
    release: (fence) => releases.push(fence),
  };
}

/** useHostRead under a HostProvider in generation "1", security epoch "1". */
async function renderRead(ctx, hook, initialProps) {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const view = renderHook(hook, {
    initialProps,
    wrapper: ({ children }) =>
      createElement(HostProvider, { client: {} }, children),
  });
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  return { view, raise };
}

const fence = (generation, securityEpoch) => ({ generation, securityEpoch });

test("a null key reads nothing", async (ctx) => {
  const host = fakeHost();
  const { view } = await renderRead(ctx, () =>
    useHostRead({ key: null, read: host.read("x"), release: host.release }),
  );
  assert.deepEqual(
    [view.result.current.data, view.result.current.failure],
    [null, null],
  );
  assert.equal(view.result.current.pending, false);
  view.unmount();
  assert.deepEqual([host.reads, host.releases], [[], []]);
});

test("a key is read in the current fence, pending until its result", async (ctx) => {
  const host = fakeHost();
  const { view } = await renderRead(ctx, () =>
    useHostRead({ key: "a", read: host.read("a"), release: host.release }),
  );
  // The provider's first generation is read too: the caller decides when a
  // key is worth reading.
  assert.deepEqual(
    host.reads.map((read) => read.fence),
    [fence("0", "0"), fence("1", "0"), fence("1", "1")],
  );
  assert.equal(view.result.current.pending, true);
  await act(async () => host.reads[2].reply.resolve("view a"));
  assert.equal(view.result.current.data, "view a");
  assert.equal(view.result.current.pending, false);
  // Late answers for audiences already left behind are dropped.
  await act(async () => host.reads[0].reply.resolve("stale"));
  await act(async () => host.reads[1].reply.resolve("stale"));
  assert.equal(view.result.current.data, "view a");
});

test("a new generation hides the old result at once and releases the old read", async (ctx) => {
  const host = fakeHost();
  const renders = [];
  const { view, raise } = await renderRead(ctx, () => {
    const { generation } = useHostSession();
    const read = useHostRead({
      key: "a",
      read: host.read("a"),
      release: host.release,
    });
    renders.push([generation, read.data, read.pending]);
    return read;
  });
  await act(async () => host.reads.at(-1).reply.resolve("view a"));
  host.releases.length = 0;
  await raise("onGeneration", "2");
  // No render of the new generation showed the old result.
  assert.deepEqual(
    renders.filter(([generation]) => generation === "2"),
    renders
      .filter(([generation]) => generation === "2")
      .map(() => ["2", null, true]),
  );
  assert.ok(renders.some(([generation]) => generation === "2"));
  assert.deepEqual(host.releases, [fence("1", "1")]);
  assert.deepEqual(host.reads.at(-1).fence, fence("2", "0"));
  assert.equal(view.result.current.pending, true);
});

test("a security epoch change hides the old result and reads again, without a release", async (ctx) => {
  const host = fakeHost();
  const { view, raise } = await renderRead(ctx, () =>
    useHostRead({ key: "a", read: host.read("a"), release: host.release }),
  );
  await act(async () => host.reads.at(-1).reply.resolve("view a"));
  host.releases.length = 0;
  await raise("onSecurityInvalidated", "2", "1");
  assert.equal(view.result.current.data, null);
  assert.equal(view.result.current.pending, true);
  assert.deepEqual(host.releases, []);
  assert.deepEqual(host.reads.at(-1).fence, fence("1", "2"));
  await act(async () => host.reads.at(-1).reply.resolve("redacted"));
  assert.equal(view.result.current.data, "redacted");
  // Unmounting releases in the fence of the last read.
  view.unmount();
  assert.deepEqual(host.releases, [fence("1", "2")]);
});

test("a version change reads again and keeps the shown result meanwhile", async (ctx) => {
  const host = fakeHost();
  const { view } = await renderRead(
    ctx,
    ({ version }) => useHostRead({ key: "a", read: host.read("a"), version }),
    { version: "1" },
  );
  await act(async () => host.reads.at(-1).reply.resolve("v1"));
  const count = host.reads.length;
  view.rerender({ version: "2" });
  assert.equal(host.reads.length, count + 1);
  assert.equal(view.result.current.data, "v1");
  assert.equal(view.result.current.pending, false);
  await act(async () => host.reads.at(-1).reply.resolve("v2"));
  assert.equal(view.result.current.data, "v2");
});

test("one read at a time: triggers during a read become one more read after it", async (ctx) => {
  const host = fakeHost();
  const { view } = await renderRead(
    ctx,
    ({ version }) => useHostRead({ key: "a", read: host.read("a"), version }),
    { version: "1" },
  );
  const count = host.reads.length;
  view.rerender({ version: "2" });
  view.result.current.retry();
  view.result.current.retry();
  assert.equal(host.reads.length, count);
  await act(async () => host.reads.at(-1).reply.resolve("first"));
  assert.equal(host.reads.length, count + 1);
  await act(async () => host.reads.at(-1).reply.resolve("second"));
  assert.equal(host.reads.length, count + 1);
  assert.equal(view.result.current.data, "second");
});

test("a rejected read is a failure, and retry reads again", async (ctx) => {
  const host = fakeHost();
  const { view } = await renderRead(ctx, () =>
    useHostRead({ key: "a", read: host.read("a") }),
  );
  const error = new Error("QueueFull");
  await act(async () => host.reads.at(-1).reply.reject(error));
  assert.deepEqual(view.result.current.failure, { error });
  assert.equal(view.result.current.data, null);
  assert.equal(view.result.current.pending, false);
  await act(async () => view.result.current.retry());
  await act(async () => host.reads.at(-1).reply.resolve("view a"));
  assert.equal(view.result.current.failure, null);
  assert.equal(view.result.current.data, "view a");
});

test("a key change releases the old key in its last fence and reads the new one", async (ctx) => {
  const host = fakeHost();
  const { view } = await renderRead(
    ctx,
    ({ key }) =>
      useHostRead({
        key,
        read: host.read(key),
        release: (released) => host.release({ key, ...released }),
      }),
    { key: "a" },
  );
  await act(async () => host.reads.at(-1).reply.resolve("view a"));
  host.releases.length = 0;
  view.rerender({ key: "b" });
  assert.deepEqual(host.releases, [{ key: "a", ...fence("1", "1") }]);
  assert.equal(host.reads.at(-1).key, "b");
  assert.equal(view.result.current.data, null);
  // The old key's late answer does not show under the new one.
  view.rerender({ key: null });
  assert.deepEqual(host.releases.at(-1), { key: "b", ...fence("1", "1") });
  assert.equal(view.result.current.pending, false);
});
