import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

// Memory in a Task as the Renderer shows it: the tool card reads the Host's
// result, never the call's arguments, and the Run says how many notes it
// carried. Product writes both; the Renderer only shows them.
const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { cleanup, fireEvent, render, screen } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { decodeMemoryToolPresentation } = await vite.ssrLoadModule(
  "/src/contracts/memory-tool.ts",
);
const { MemoryToolDetails, memoryToolHasDetails, memoryToolSummary } =
  await vite.ssrLoadModule("/src/components/MemoryToolCards.tsx");
const { decodeAppSnapshot } = await vite.ssrLoadModule(
  "/src/contracts/decode-contracts.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.after(async () => vite.close());
test.afterEach(() => cleanup());

const t = (id, values) => translate("en-US", id, values);
const zh = (id, values) => translate("zh-CN", id, values);

function details(card) {
  render(
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      createElement("main", null, [
        createElement("h1", { key: "h" }, "Tool"),
        createElement(MemoryToolDetails, { key: "d", presentation: card }),
      ]),
    ),
  );
}

function presentation(action, result) {
  return decodeMemoryToolPresentation(
    { kind: "memory", action, result: JSON.stringify(result) },
    "$.presentation",
  );
}

const saved = {
  saved: "clients",
  scope: "project",
  project: "Annual report",
  version: "0123456789abcdef",
  type: "project",
  description: "Client list is on sheet two",
  text: "The client list lives on the second sheet.",
};

const listedNote = {
  id: "tone",
  type: "feedback",
  description: "Answer briefly",
  updated_at: "2026-12-18",
  version: "0123456789abcdef",
};

test("a write's card is one line: what the store wrote, and where", () => {
  const card = presentation("save", saved);
  assert.equal(card.result.status, "saved");
  assert.equal(card.result.note.text, saved.text);
  assert.equal(
    memoryToolSummary(card, t),
    "Remembered: Client list is on sheet two (project: Annual report)",
  );
  assert.equal(
    memoryToolSummary(card, zh),
    "已记住：Client list is on sheet two（项目：Annual report）",
  );
  const weekly = presentation("save", {
    saved: "weekly-report",
    scope: "global",
    version: "0123456789abcdef",
    type: "feedback",
    description: "周报发给张三",
    text: "每周五把周报发给张三。",
  });
  assert.equal(memoryToolSummary(weekly, zh), "已记住：周报发给张三（全局）");
  const updated = presentation("update", {
    updated: "tone",
    scope: "global",
    version: "fedcba9876543210",
    type: "feedback",
    description: "Answer in short paragraphs",
    text: "Short paragraphs, conclusions first.",
    previous: {
      type: "feedback",
      description: "Answer briefly",
      text: "Keep answers short.",
    },
  });
  assert.equal(
    memoryToolSummary(updated, t),
    "Updated memory: Answer in short paragraphs (global)",
  );
  assert.equal(
    memoryToolSummary(updated, zh),
    "已更新记忆：Answer in short paragraphs（全局）",
  );
  const deleted = presentation("delete", {
    deleted: "tone",
    scope: "global",
    type: "feedback",
    description: "Answer briefly",
    text: "Keep answers short.",
  });
  assert.equal(
    memoryToolSummary(deleted, t),
    "Deleted memory: Answer briefly (global)",
  );
  assert.equal(
    memoryToolSummary(deleted, zh),
    "已删除记忆：Answer briefly（全局）",
  );
  assert.equal(
    memoryToolSummary(
      presentation("list", {
        scope: "global",
        notes: [listedNote],
        count: 1,
        limit: 100,
      }),
      t,
    ),
    "Listed memories",
  );
  const refused = presentation("save", {
    status: "refused",
    reason: "contains_credential",
    message: "The note looks like it holds a password, key or token.",
  });
  assert.equal(
    memoryToolSummary(refused, t),
    "It looks like a password or key; nothing saved",
  );
});

test("a write's card opens to the note's text and the hint, with nothing to press", async () => {
  const card = presentation("update", {
    updated: "tone",
    scope: "global",
    version: "fedcba9876543210",
    type: "feedback",
    description: "Answer in short paragraphs",
    text: "Short paragraphs, conclusions first.",
    previous: {
      type: "feedback",
      description: "Answer briefly",
      text: "Keep answers short.",
    },
  });
  assert.equal(memoryToolHasDetails(card), true);
  details(card);
  await screen.findByText("Short paragraphs, conclusions first.");
  await screen.findByText(
    "You can turn off memory in Settings. To review or change a memory, just tell MetaWork.",
  );
  assert.equal(screen.queryAllByRole("button").length, 0);
  assert.ok(
    screen.queryByText("Keep answers short.") === null,
    "the card shows the note as it now stands",
  );
  assert.equal(
    zh("memory.tool.hint"),
    "可以在设置里关闭记忆；想查看或修改，直接告诉 MetaWork。",
  );
});

test("a card that is not a write, or a delete it may not show, does not open", async () => {
  const card = presentation("view", {
    scope: "global",
    ...listedNote,
    text: "Keep answers short.",
  });
  assert.equal(memoryToolSummary(card, t), "Read memory: Answer briefly");
  assert.equal(memoryToolHasDetails(card), false);
  // A file whose content may not be shown is deleted without it: the line
  // names it by its id.
  const removed = presentation("delete", {
    deleted: "tainted",
    scope: "global",
  });
  assert.equal(
    memoryToolSummary(removed, t),
    "Deleted memory: tainted (global)",
  );
  assert.equal(memoryToolHasDetails(removed), false);
  details(removed);
  await screen.findByRole("heading", { name: "Tool" });
  assert.ok(
    screen.queryByText(/turn off memory in Settings/u) === null,
    "nothing to open",
  );
});

test("the decoder refuses results that break the tool's shapes", () => {
  // Only an update replaces a note.
  assert.throws(() =>
    presentation("save", {
      ...saved,
      previous: { type: "user", description: "d", text: "t" },
    }),
  );
  // A stored note has a version; a deleted one none.
  assert.throws(() => presentation("save", { ...saved, version: undefined }));
  assert.throws(() =>
    presentation("delete", { deleted: "x", scope: "global", version: "1" }),
  );
  assert.throws(() => presentation("save", { ...saved, scope: "team" }));
  assert.throws(() =>
    presentation("save", { ...saved, description: undefined }),
  );
  assert.throws(() =>
    decodeMemoryToolPresentation(
      { kind: "memory", action: "forget", result: null },
      "$",
    ),
  );
  // A listed note's date is `updated_at`; `updated` names an update.
  const { updated_at, ...undated } = listedNote;
  const misdated = { ...undated, updated: updated_at };
  assert.throws(() =>
    presentation("list", {
      scope: "global",
      notes: [misdated],
      count: 1,
      limit: 100,
    }),
  );
  assert.throws(() =>
    presentation("view", { scope: "global", ...misdated, text: "t" }),
  );
  // A result the tool never writes leaves the card without one.
  assert.equal(presentation("save", { unknown: true }).result, null);
});

test("a Run says how many notes it carried, and nothing else", () => {
  const fixture = JSON.parse(
    readFileSync(
      new URL(
        "../frontend/src/contracts/__fixtures__/product-view.fixture",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const run = (memory) => {
    const view = structuredClone(fixture);
    view.taskPage.task.runs[0].memory = memory;
    return decodeAppSnapshot(view).taskPage.task.runs[0].memory;
  };
  assert.equal(run(null), null);
  assert.deepEqual(run({ state: "off" }), { state: "off" });
  assert.deepEqual(
    run({
      state: "applied",
      global: 3,
      project: 2,
      omitted: 0,
      reinstalled: true,
    }),
    { state: "applied", global: 3, project: 2, omitted: 0, reinstalled: true },
  );
  assert.deepEqual(run({ state: "unavailable", reason: "not_installed" }), {
    state: "unavailable",
    reason: "not_installed",
  });
  assert.throws(() => run({ state: "applied", global: 1 }));
  assert.throws(() => run({ state: "used", count: 1 }));
  assert.throws(() =>
    run({
      state: "applied",
      global: -1,
      project: 0,
      omitted: 0,
      reinstalled: false,
    }),
  );
  assert.equal(
    translate("zh-CN", "task.memory.applied", { n: "5" }),
    "本轮带入 5 条记忆",
  );
});
