import assert from "node:assert/strict";
import test from "node:test";

import { importLegacyHandoffDrafts } from "../frontend/src/app/legacy-handoff-drafts-import.ts";
import { HostDraftStore } from "../frontend/src/features/composer/host-drafts.ts";

const timing = {
  debounceMs: 500,
  maxWaitMs: 2000,
  minRetryMs: 1000,
  maxRetryMs: 30000,
};

/** A Host that keeps drafts in a map and answers when told to. */
function fakeHost({ available = true } = {}) {
  const stored = new Map();
  const writes = [];
  const host = {
    stored,
    writes,
    outcomes: [],
    reads: 0,
    available,
    async describeDrafts() {
      if (!host.available) throw new Error("no drafts");
      const tasks = [],
        projects = [],
        handoffs = [];
      for (const [key, value] of stored) {
        const [kind, id] = key.split(":");
        if (kind === "task") tasks.push(id);
        else if (kind === "new") projects.push(id);
        else if (kind === "handoff")
          handoffs.push({ operationId: id, ...value });
      }
      return {
        available: true,
        store: "c".repeat(32),
        tasks,
        projects,
        handoffs,
      };
    },
    async readDraft(slot) {
      host.reads++;
      const value = stored.get(key(slot));
      return value === undefined
        ? { state: "missing", value: null }
        : { state: "ready", value };
    },
    async writeDraft(slot, value) {
      writes.push([key(slot), value]);
      const outcome = host.outcomes.shift() ?? (value ? "saved" : "removed");
      if (outcome === "saved") stored.set(key(slot), value);
      if (outcome === "removed") stored.delete(key(slot));
      return outcome;
    },
  };
  return host;
}

function key(slot) {
  return `${slot.kind}:${slot.taskId ?? slot.project ?? slot.operationId}`;
}

const task = (taskId) => ({ kind: "task", taskId });
const text = (value) => ({
  draft: {
    kind: "text",
    quotes: [],
    text: value,
    attachmentsReloadRequired: false,
  },
});

async function settle() {
  for (let index = 0; index < 10; index++) await Promise.resolve();
}

test("drafts are written after a pause, at least every two seconds, and read back by a new page", async (ctx) => {
  ctx.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const host = fakeHost();
  const store = new HostDraftStore(host, timing);
  await store.connect();
  assert.equal(store.state, "host");
  assert.equal(store.ready(task("1")), true);
  store.set(task("1"), text("h"));
  ctx.mock.timers.tick(300);
  store.set(task("1"), text("he"));
  ctx.mock.timers.tick(499);
  await settle();
  assert.equal(host.writes.length, 0);
  ctx.mock.timers.tick(1);
  await settle();
  assert.deepEqual(host.writes, [["task:1", text("he")]]);
  // Continuous typing still lands within two seconds of the first change.
  for (let index = 0; index < 8; index++) {
    store.set(task("1"), text("x".repeat(index)));
    ctx.mock.timers.tick(250);
    await settle();
  }
  assert.equal(host.writes.length, 2);
  assert.equal(host.writes[1][1].draft.text.length, 7);
  ctx.mock.timers.tick(500);
  await settle();
  assert.deepEqual(host.stored.get("task:1"), text("x".repeat(7)));
  // A new page reads what the Host keeps.
  const reloaded = new HostDraftStore(host, timing);
  await reloaded.connect();
  assert.deepEqual(reloaded.peek(task("1")), text("x".repeat(7)));
  assert.equal(reloaded.ready(task("1")), true);
  assert.equal(reloaded.peek(task("2")), null);
});

test("emptying a draft removes it at once, and one write per slot is in flight", async (ctx) => {
  ctx.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const host = fakeHost();
  host.stored.set("task:1", text("old"));
  const store = new HostDraftStore(host, timing);
  await store.connect();
  store.set(task("1"), null);
  ctx.mock.timers.tick(0);
  await settle();
  assert.deepEqual(host.writes, [["task:1", null]]);
  assert.equal(host.stored.has("task:1"), false);
  // A slow write: the next value waits for it, and only the newest is sent.
  let release;
  const slow = host.writeDraft;
  host.writeDraft = (slot, value) =>
    new Promise((resolve) => {
      release = () => resolve(slow(slot, value));
    });
  store.set(task("2"), text("a"));
  ctx.mock.timers.tick(500);
  await settle();
  store.set(task("2"), text("ab"));
  store.set(task("2"), text("abc"));
  ctx.mock.timers.tick(500);
  await settle();
  assert.equal(host.writes.length, 1);
  host.writeDraft = slow;
  release();
  await settle();
  ctx.mock.timers.tick(0);
  await settle();
  assert.deepEqual(host.writes.slice(1), [
    ["task:2", text("a")],
    ["task:2", text("abc")],
  ]);
});

test("a write the Host could not record is retried with a growing delay", async (ctx) => {
  ctx.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const host = fakeHost();
  host.outcomes.push("busy", "failed");
  const store = new HostDraftStore(host, timing);
  await store.connect();
  store.set(task("1"), text("keep"));
  ctx.mock.timers.tick(500);
  await settle();
  assert.equal(host.writes.length, 1);
  ctx.mock.timers.tick(999);
  await settle();
  assert.equal(host.writes.length, 1);
  ctx.mock.timers.tick(1);
  await settle();
  assert.equal(host.writes.length, 2);
  ctx.mock.timers.tick(1999);
  await settle();
  assert.equal(host.writes.length, 2);
  ctx.mock.timers.tick(1);
  await settle();
  assert.equal(host.writes.length, 3);
  assert.deepEqual(host.stored.get("task:1"), text("keep"));
  // Refused for good: the Host keeps what it had, nothing is retried.
  host.outcomes.push("too_large");
  store.set(task("1"), text("too long"));
  ctx.mock.timers.tick(500);
  await settle();
  ctx.mock.timers.tick(60000);
  await settle();
  assert.equal(host.writes.length, 4);
  assert.deepEqual(host.stored.get("task:1"), text("keep"));
});

test("a submitted draft stays on the Host until the submission is accepted", async (ctx) => {
  ctx.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const host = fakeHost();
  const store = new HostDraftStore(host, timing);
  await store.connect();
  store.set(task("1"), text("send me"));
  // Sent before the debounce ran: the held text is written as it is.
  store.hold(task("1"));
  assert.equal(store.peek(task("1")), null);
  ctx.mock.timers.tick(0);
  await settle();
  assert.deepEqual(host.stored.get("task:1"), text("send me"));
  store.release(task("1"), false);
  ctx.mock.timers.tick(5000);
  await settle();
  assert.deepEqual(host.stored.get("task:1"), text("send me"));
  store.hold(task("1"));
  store.release(task("1"), true);
  ctx.mock.timers.tick(0);
  await settle();
  assert.equal(host.stored.has("task:1"), false);
  // Typing after sending replaces the held text; acceptance keeps it.
  store.set(task("1"), text("first"));
  ctx.mock.timers.tick(500);
  await settle();
  store.hold(task("1"));
  store.set(task("1"), text("second"));
  store.release(task("1"), true);
  ctx.mock.timers.tick(500);
  await settle();
  assert.deepEqual(host.stored.get("task:1"), text("second"));
});

test("persist reports whether the Host recorded the value", async (ctx) => {
  const host = fakeHost();
  const store = new HostDraftStore(host, timing);
  await store.connect();
  const slot = { kind: "handoff", operationId: "a".repeat(32) };
  const record = {
    source: { account: "b".repeat(64), referenced: "T", canonical: "T" },
    title: null,
    aliases: ["T"],
    model: null,
    pendingWorkspace: "3",
  };
  assert.equal(await store.persist(slot, record), true);
  assert.deepEqual(host.stored.get(`handoff:${"a".repeat(32)}`), record);
  assert.deepEqual(store.handoffRecords(), [
    { operationId: "a".repeat(32), record },
  ]);
  host.outcomes.push("quota_exceeded");
  assert.equal(
    await store.persist(
      { kind: "handoff", operationId: "f".repeat(32) },
      record,
    ),
    false,
  );
  ctx.mock.timers.enable({ apis: ["setTimeout"] });
});

test("without a Host that keeps drafts the store keeps them in memory", async () => {
  const host = fakeHost({ available: false });
  const store = new HostDraftStore(host, timing);
  assert.equal(store.ready(task("1")), false);
  await store.connect();
  assert.equal(store.state, "memory");
  assert.equal(store.ready(task("1")), true);
  store.set(task("1"), text("memory"));
  assert.deepEqual(store.peek(task("1")), text("memory"));
  assert.equal(host.writes.length, 0);
  assert.equal(await store.persist(task("2"), text("x")), true);
});

test("a stored draft is not editable until it was read, and a new connection resends what was left", async (ctx) => {
  ctx.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const host = fakeHost();
  host.stored.set("task:1", text("stored"));
  let unblock;
  const read = host.readDraft;
  host.readDraft = (slot) =>
    new Promise((resolve) => {
      unblock = () => resolve(read(slot));
    });
  const store = new HostDraftStore(host, timing);
  const connecting = store.connect();
  await settle();
  assert.equal(store.ready(task("1")), false);
  assert.equal(store.ready(task("2")), true);
  unblock();
  await connecting;
  assert.equal(store.ready(task("1")), true);
  assert.deepEqual(store.peek(task("1")), text("stored"));
  host.readDraft = read;
  // The connection drops before the write goes out.
  store.set(task("1"), text("unsent"));
  store.disconnect();
  ctx.mock.timers.tick(5000);
  await settle();
  assert.equal(host.writes.length, 0);
  await store.connect();
  ctx.mock.timers.tick(0);
  await settle();
  assert.deepEqual(host.stored.get("task:1"), text("unsent"));
});

test("an old handoff's quoted message is imported as plain text, and stays chosen", async (ctx) => {
  const operationId = "1".repeat(32);
  const storeId = "c".repeat(32);
  const old = new Map([
    [
      "metawork.handoff.v1." + operationId,
      JSON.stringify({
        operationId,
        storeId,
        source: {
          binding: "1",
          account: "a".repeat(64),
          referenced: "T-1",
          canonical: "T-1",
        },
        title: "Review",
        aliases: ["T-1"],
        model: null,
        pendingWorkspace: null,
        originalMessage: {
          quote: "> Ana · #T-1\n> \n> > nested\n> end",
          included: true,
        },
      }),
    ],
  ]);
  ctx.after(() => delete globalThis.window);
  globalThis.window = {
    localStorage: {
      get length() {
        return old.size;
      },
      key: (index) => [...old.keys()][index] ?? null,
      getItem: (key) => old.get(key) ?? null,
      removeItem: (key) => old.delete(key),
    },
  };
  let imported = [];
  await importLegacyHandoffDrafts({
    describeDrafts: async () => ({ available: true, store: storeId }),
    importLegacyDrafts: async (items) => {
      imported = items;
      return new Map(items.map((item) => [item.operationId, "imported"]));
    },
  });
  assert.equal(imported.length, 1);
  assert.deepEqual(imported[0].content.originalMessage, {
    text: "Ana · #T-1\n\n> nested\nend",
    included: true,
  });
  assert.equal(old.size, 0);
});
