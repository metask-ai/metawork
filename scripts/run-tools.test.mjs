import assert from "node:assert/strict";
import test from "node:test";

import { JSDOM } from "jsdom";

import { decodeRunProcessPage } from "../frontend/src/contracts/decode-contracts.ts";
import {
  RunToolsCache,
  runToolsKey,
  useProcessGroup,
  useProcessRecords,
} from "../frontend/src/features/tasks/run-tools.ts";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  url: "http://localhost/",
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  HTMLElement: dom.window.HTMLElement,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
const { act, cleanup, renderHook, waitFor } =
  await import("./renderer-testing-library.mjs");
test.afterEach(() => cleanup());

function tool(order, state = "completed", overrides = {}) {
  return {
    afterOutputCount: 0,
    bash: null,
    presentation: null,
    errorDetail: null,
    mcpToolName: null,
    connectorNamespace: null,
    approvalRequestId: null,
    id: `tool-${order}`,
    order: String(order),
    name: "Read",
    input: "",
    progress: "",
    content: "",
    state,
    isError: false,
    elapsedMs: "1",
    inputTruncated: false,
    progressTruncated: false,
    contentTruncated: false,
    redacted: false,
    fileRefs: [],
    ...overrides,
  };
}

function page(tools, overrides = {}) {
  return {
    generation: "1",
    requestId: "1",
    state: "ready",
    securityEpoch: "1",
    revision: "4",
    total: "3",
    entries: tools,
    nextAfterOrder: null,
    ...overrides,
  };
}

test("Tool pages decode strictly in activity order after their cursor", () => {
  const decoded = decodeRunProcessPage(
    page([tool(2), tool(3, "completed", { transportTruncated: true })], {
      nextAfterOrder: "3",
    }),
    "1",
  );
  assert.equal(decoded.entries[1].transportTruncated, true);
  assert.equal(decoded.nextAfterOrder, "3");
  for (const invalid of [
    page([tool(1)]),
    page([tool(3), tool(2)]),
    page([tool(2), { ...tool(3), id: "tool-2" }]),
    page([tool(2)], { nextAfterOrder: "5" }),
    page([tool(2)], { state: "missing" }),
    page([tool(2, "completed", { transportTruncated: false })]),
    page([tool(2)], { extra: true }),
  ])
    assert.throws(() => decodeRunProcessPage(invalid, "1"));
  assert.deepEqual(
    decodeRunProcessPage(page([], { state: "missing", total: "0" }), "0")
      .entries,
    [],
  );
});

test("process pages interleave thinking and tools with a single cursor", () => {
  const block = {
    kind: "thinking",
    order: "3",
    afterOutputCount: 1,
    text: "safe",
    redacted: true,
    truncated: false,
    elapsedMs: "12",
  };
  const records = [tool(2), block, tool(5, "running", { afterOutputCount: 2 })];
  assert.deepEqual(
    decodeRunProcessPage(page(records, { nextAfterOrder: "5" }), "1").entries,
    records,
  );
  for (const invalid of [
    { ...block, order: "2" },
    { ...block, afterOutputCount: null },
    { ...block, elapsedMs: 12 },
    { ...block, transportTruncated: false },
    { ...block, kind: "unknown" },
  ])
    assert.throws(() => decodeRunProcessPage(page([tool(2), invalid]), "1"));
});

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((settle, fail) => {
    resolve = settle;
    reject = fail;
  });
  return { promise, resolve, reject };
}

async function settled(cache, key) {
  for (let turn = 0; turn < 100 && cache.get(key).status === "loading"; turn++)
    await new Promise((resolve) => setImmediate(resolve));
}

const range = { firstOrder: "21", lastOrder: "40" };
const groupKey = runToolsKey("1", "1", "1") + ":21";
test("expanding a group reads only its range across pages, and keeps its calls", async () => {
  const cache = new RunToolsCache(),
    calls = [];
  const thought = { kind: "thinking", order: "22", text: "reason" };
  const bounds = [];
  await cache.read(
    async (t, r, cursor, through) => {
      calls.push(cursor);
      bounds.push(through);
      return cursor === "20"
        ? page([tool(21), thought], { nextAfterOrder: "22" })
        : page([tool(40), tool(41)]);
    },
    "1",
    "1",
    "1",
    range,
    "4",
  );
  assert.deepEqual(calls, ["20", "22"]);
  // Every read asks the Host to stop at the group's last order.
  assert.deepEqual(bounds, ["40", "40"]);
  // Thinking is never shown among the steps.
  assert.deepEqual(
    cache.get(groupKey).entries.map((x) => x.order),
    ["21", "40"],
  );
});
test("a group of any length is read while its Run moves on, then only from its first call still in flight", async () => {
  const cache = new RunToolsCache();
  const long = { firstOrder: "1", lastOrder: "45" };
  const key = runToolsKey("1", "1", "1") + ":1";
  let inFlight = 12;
  let revision = 7;
  const reads = [];
  // Pages of twenty; the Run reports something new before each of them.
  const loader = async (task, run, cursor, through) => {
    reads.push(Number(cursor));
    const last = Math.min(Number(cursor) + 20, Number(through));
    const calls = [];
    for (let order = Number(cursor) + 1; order <= last; order += 1)
      calls.push(tool(order, order === inFlight ? "running" : "completed"));
    return page(calls, {
      revision: String(revision++),
      nextAfterOrder: last < Number(through) ? String(last) : null,
    });
  };
  await cache.read(loader, "1", "1", "1", long, "7");
  const states = () =>
    cache.get(key).entries.map((call) => `${call.order} ${call.state}`);
  assert.equal(cache.get(key).status, "ready");
  assert.deepEqual(reads, [0, 20, 40]);
  assert.equal(states().length, 45);
  assert.equal(states()[11], "12 running");
  // It counts as old as its first page: the call may have ended since.
  assert.equal(cache.get(key).revision, "7");

  reads.length = 0;
  inFlight = 46;
  const grown = { firstOrder: "1", lastOrder: "46" };
  await cache.read(loader, "1", "1", "1", grown, "10");
  assert.deepEqual(reads, [11, 31]);
  assert.equal(states().length, 46);
  assert.equal(states()[11], "12 completed");
  assert.equal(states()[45], "46 running");

  // What had ended is not read again, and a group that ended asks nothing.
  reads.length = 0;
  inFlight = 0;
  await cache.read(loader, "1", "1", "1", grown, "12");
  assert.deepEqual(reads, [45]);
  await cache.read(loader, "1", "1", "1", grown, "14");
  assert.deepEqual(reads, [45]);
  assert.equal(states().length, 46);
  assert.equal(new Set(states()).size, 46);
});
test("a withdrawn entry and a late page cannot overwrite a newer revision", async () => {
  const cache = new RunToolsCache();
  let settle;
  const pending = cache.read(
    () =>
      new Promise((resolve) => {
        settle = resolve;
      }),
    "1",
    "1",
    "1",
    range,
    "4",
  );
  await cache.read(
    async () => page([], { revision: "5" }),
    "1",
    "1",
    "1",
    range,
    "5",
  );
  settle(page([tool(22)]));
  await pending;
  assert.deepEqual(cache.get(groupKey).entries, []);
  assert.equal(cache.get(groupKey).revision, "5");
});
test("a page from a different process revision cannot restore withdrawn content", async () => {
  const cache = new RunToolsCache();
  await cache.read(async () => page([tool(21)]), "1", "1", "1", range, "5");
  assert.equal(cache.get(groupKey).status, "error");
  assert.deepEqual(cache.get(groupKey).entries, []);
});

test("a newer process revision is kept as the latest content", async () => {
  const cache = new RunToolsCache();
  await cache.read(
    async () => page([tool(21)], { revision: "6" }),
    "1",
    "1",
    "1",
    range,
    "5",
  );
  assert.equal(cache.get(groupKey).status, "ready");
  assert.equal(cache.get(groupKey).revision, "6");
});
test("refreshing keeps the last ready entries until the newer page arrives", async () => {
  const cache = new RunToolsCache();
  await cache.read(async () => page([tool(21)]), "1", "1", "1", range, "4");
  let settle;
  const pending = cache.read(
    () =>
      new Promise((resolve) => {
        settle = resolve;
      }),
    "1",
    "1",
    "1",
    range,
    "5",
  );
  assert.equal(cache.get(groupKey).status, "ready");
  assert.equal(cache.get(groupKey).refreshing, true);
  assert.deepEqual(
    cache.get(groupKey).entries.map((x) => x.order),
    ["21"],
  );
  settle(page([tool(21), tool(22)], { revision: "5" }));
  await pending;
  assert.equal(cache.get(groupKey).revision, "5");
  assert.equal(cache.get(groupKey).refreshing, undefined);
  assert.deepEqual(
    cache.get(groupKey).entries.map((x) => x.order),
    ["21", "22"],
  );
});
test("a failed refresh keeps the last entries and does not retry that revision by itself", async () => {
  const cache = new RunToolsCache();
  await cache.read(async () => page([tool(21)]), "1", "1", "1", range, "4");
  let calls = 0;
  const failing = async () => {
    calls++;
    throw new Error("offline");
  };
  await cache.read(failing, "1", "1", "1", range, "5");
  assert.equal(cache.get(groupKey).status, "ready");
  assert.equal(cache.get(groupKey).revision, "4");
  assert.deepEqual(
    cache.get(groupKey).entries.map((x) => x.order),
    ["21"],
  );
  await cache.read(failing, "1", "1", "1", range, "5");
  assert.equal(calls, 1);
  await cache.read(failing, "1", "1", "1", range, "5", true);
  assert.equal(calls, 2);
});
test("a streaming Run keeps an open group's rows on screen and refreshes it at most once per interval", async () => {
  const cache = new RunToolsCache();
  let calls = 0;
  let latest = 4;
  const loader = async () => {
    calls++;
    return page([tool(21, "failed")], { revision: String(latest) });
  };
  const source = (revision) => ({
    cache,
    taskId: "1",
    runId: "1",
    securityEpoch: "1",
    revision: String(revision),
    loader,
  });
  const view = renderHook(
    ({ revision }) => useProcessGroup(source(revision), range, true),
    { initialProps: { revision: 4 } },
  );
  await waitFor(() => assert.equal(view.result.current.page?.status, "ready"));
  for (let revision = 5; revision <= 14; revision++) {
    latest = revision;
    view.rerender({ revision });
    assert.equal(view.result.current.page?.status, "ready");
    assert.equal(view.result.current.page?.entries.length, 1);
  }
  assert.equal(calls, 1);
  await waitFor(() => assert.equal(cache.get(groupKey).revision, "14"), {
    timeout: 2000,
  });
  assert.equal(calls, 2);
});

test("changing Task or security epoch drops pending pages", async () => {
  const cache = new RunToolsCache();
  let settle;
  const pending = cache.read(
    () =>
      new Promise((resolve) => {
        settle = resolve;
      }),
    "1",
    "1",
    "1",
    range,
    "4",
  );
  cache.retain("2", "2");
  settle(page([tool(21)]));
  await pending;
  assert.equal(cache.get(groupKey), undefined);
  await cache.read(
    async () => page([tool(21)], { securityEpoch: "other" }),
    "1",
    "1",
    "1",
    range,
    "4",
  );
  assert.equal(cache.get(groupKey).status, "error");
  await cache.read(
    async () => page([tool(21)]),
    "1",
    "1",
    "1",
    range,
    "4",
    true,
  );
  assert.equal(cache.get(groupKey).status, "ready");
});
test("a collapsed group reads nothing, reopening reuses the matching revision", async () => {
  const cache = new RunToolsCache();
  let calls = 0;
  const source = {
    cache,
    taskId: "1",
    runId: "1",
    securityEpoch: "1",
    revision: "4",
    loader: async () => {
      calls++;
      return page([tool(21)]);
    },
  };
  const view = renderHook(({ open }) => useProcessGroup(source, range, open), {
    initialProps: { open: false },
  });
  assert.equal(calls, 0);
  view.rerender({ open: true });
  await waitFor(() => assert.equal(view.result.current.page?.status, "ready"));
  view.rerender({ open: false });
  view.rerender({ open: true });
  assert.equal(calls, 1);
});

test("several groups' records read once each, share an open group's pages, and serve while a new group loads", async () => {
  const cache = new RunToolsCache();
  const reads = [];
  let release;
  const second = new Promise((resolve) => (release = resolve));
  const source = {
    cache,
    taskId: "1",
    runId: "1",
    securityEpoch: "1",
    revision: "4",
    loader: async (task, run, cursor, through) => {
      reads.push([cursor, through]);
      if (through === "60") await second;
      return page(through === "60" ? [tool(55)] : [tool(21), tool(40)]);
    },
  };
  const first = { firstOrder: "21", lastOrder: "40" };
  const later = { firstOrder: "55", lastOrder: "60" };
  // Not asked: nothing is read.
  const view = renderHook(
    ({ ranges, enabled }) => useProcessRecords(source, ranges, enabled),
    { initialProps: { ranges: [first], enabled: false } },
  );
  assert.equal(view.result.current, undefined);
  assert.deepEqual(reads, []);
  view.rerender({ ranges: [first], enabled: true });
  await waitFor(() =>
    assert.deepEqual(
      view.result.current?.map((entry) => entry.order),
      ["21", "40"],
    ),
  );
  // An open group of the same range reads nothing more.
  const group = renderHook(() => useProcessGroup(source, first, true));
  assert.equal(group.result.current.page?.status, "ready");
  // A group that just started does not take the first one's records away.
  view.rerender({ ranges: [first, later], enabled: true });
  await waitFor(() => assert.equal(reads.length, 2));
  assert.deepEqual(
    view.result.current?.map((entry) => entry.order),
    ["21", "40"],
  );
  await act(async () => release());
  await waitFor(() =>
    assert.deepEqual(
      view.result.current?.map((entry) => entry.order),
      ["21", "40", "55"],
    ),
  );
  assert.deepEqual(reads, [
    ["20", "40"],
    ["54", "60"],
  ]);
});
