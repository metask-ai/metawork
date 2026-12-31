import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useMemo } from "react";
import { createServer } from "vite";

import {
  changedFiles,
  orderedFileChanges,
} from "../frontend/src/stores/file-change-groups.ts";

// What a Task's turns changed, as the review reads and shows it: the hook
// with a Host that answers when the test says, and the page it feeds.

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
dom.window.PointerEvent ??= dom.window.MouseEvent;
Object.assign(
  globalThis,
  Object.fromEntries(
    [
      "document",
      "Node",
      "NodeFilter",
      "DocumentFragment",
      "Element",
      "HTMLElement",
      "HTMLButtonElement",
      "HTMLInputElement",
      "MutationObserver",
      "PointerEvent",
    ].map((key) => [key, dom.window[key]]),
  ),
  {
    window: dom.window,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  },
);
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
HTMLElement.prototype.scrollIntoView ??= () => {};
HTMLElement.prototype.hasPointerCapture ??= () => false;

const { act, cleanup, fireEvent, render, waitFor } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const load = (path) => vite.ssrLoadModule(`/src/${path}`);
const { FileChangesView } = await load(
  "features/task-panel/FileChangesView.tsx",
);
const { useFileChanges } = await load("features/task-panel/useFileChanges.ts");
const { useTaskPanelViewStates } = await load(
  "features/task-panel/useTaskPanelViewStates.ts",
);
const { diffRows } = await load("features/task-panel/diff-lines.ts");
const { highlightHunks, markSegments } = await load(
  "features/task-panel/diff-highlight.ts",
);
const { highlightSource } = await load(
  "features/task-panel/syntax-highlight.ts",
);
const { parseRecordedDiff } = await load(
  "features/task-panel/recorded-diff.ts",
);
const { FileMenuProvider, FileMenuScope } = await load(
  "components/FileMenu.tsx",
);
const { I18nContext } = await load("i18n/context.ts");
const { translate } = await load("i18n/runtime.ts");
const t = (id, values) => translate("en-US", id, values);

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const all = (selector) => [...document.querySelectorAll(selector)];
const text = (selector) =>
  document.querySelector(selector)?.textContent ?? null;
const click = (element) => act(async () => fireEvent.click(element));

function change(id, path, overrides = {}) {
  return {
    id,
    order: id.match(/\d+/)[0],
    kind: "modified",
    status: "applied",
    displayPath: path,
    fromDisplayPath: null,
    beforeBytes: "10",
    afterBytes: "10",
    diffAvailable: true,
    diffComplete: true,
    redacted: false,
    ...overrides,
  };
}
const run = (id, changes, overrides = {}) => ({
  id,
  terminal: { outcome: "completed" },
  fileChanges: { observation: "complete", changes },
  ...overrides,
});
const manifestOf = (...entries) =>
  entries.map(([id, excerpt = `message ${id}`, contentVersion = "1"]) => ({
    id,
    excerpt,
    contentVersion,
    submittedAtUnixMs: "1798000000000",
  }));
const ready = (content, overrides = {}) => ({
  status: "ready",
  content,
  complete: true,
  redacted: false,
  ...overrides,
});
const replaced = (before, after, line = 1) =>
  ready(`@@ -${line} +${line} @@\n-${before}\n+${after}\n`);

/** A Host whose answers wait for the test, unless `answers` has them. */
function host(answers = {}) {
  const asked = [];
  const ask = (name, args, known) =>
    new Promise((resolve, reject) => {
      asked.push({ name, args, resolve, reject });
      if (known instanceof Error) reject(known);
      else if (known !== undefined) resolve(known);
    });
  return {
    asked,
    named: (name) => asked.filter((request) => request.name === name),
    diff: (taskId, runId, id) => ask("diff", [taskId, runId, id], answers[id]),
    changes: (taskId, after) => ask("changes", [taskId, after], answers.list),
  };
}

let panel;
function Review({
  client,
  runs,
  manifest,
  scope = null,
  opened = true,
  showing = true,
  ready: takes = true,
  menuFile = () => null,
  onOpenFile = () => {},
  onScopeChange = () => {},
}) {
  const task = useMemo(() => ({ id: "3", runs }), [runs]);
  const review = useFileChanges({
    client,
    task,
    manifest,
    scope,
    opened,
    showing,
    ready: takes,
  });
  const views = useTaskPanelViewStates(useMemo(() => new Set(["review"]), []));
  const state = views.stateFor("review");
  panel = review;
  if (!opened || !showing) return null;
  return createElement(FileChangesView, {
    key: JSON.stringify([review.opening, review.scope]),
    review,
    manifest: manifest ?? [],
    filesAvailable: takes,
    menuFile,
    onOpenFile,
    onScopeChange,
    expandedFiles: state.expandedFiles,
    onFilesExpandedChange: (keys, expanded) =>
      views.setFilesExpanded("review", keys, expanded),
    scrollTop: state.scrollTop,
    onScrollTopChange: (scrollTop) => views.setScrollTop("review", scrollTop),
  });
}

function show(props, wrap = (view) => view) {
  const element = (next) =>
    createElement(
      I18nContext.Provider,
      { value: { locale: "en-US", setLocale() {}, t } },
      wrap(createElement(Review, next)),
    );
  const view = render(element(props));
  let current = props;
  return {
    async update(next) {
      current = { ...current, ...next };
      await act(async () => view.rerender(element(current)));
    },
  };
}

const file = (path) =>
  all(".file-change").find(
    (entry) => entry.getAttribute("aria-label") === path,
  );
const names = () =>
  all(".file-change").map((entry) => entry.getAttribute("aria-label"));
const lines = (within = document) =>
  [...within.querySelectorAll(".file-change-line")].map(
    (line) => line.textContent,
  );
const totals = () => text(".file-changes-toolbar .file-change-counts .sr-only");

test("a file is one file through its changes and moves", () => {
  const files = changedFiles(
    [
      change("c1", "a.ts"),
      change("c2", "b.ts", { kind: "created" }),
      change("c3", "a.ts", { status: "partial" }),
      change("c4", "lib/a.ts", { kind: "moved", fromDisplayPath: "a.ts" }),
      // Something else takes the old path after the move.
      change("c5", "a.ts", { kind: "created" }),
      change("c6", "b.ts", { kind: "deleted" }),
      change("c7", "lib/a.ts"),
      change("c8", "c.ts", { kind: "deleted" }),
      change("c9", "c.ts", { kind: "created" }),
      change("c10", "d.ts", { kind: "moved", fromDisplayPath: "e.ts" }),
      change("c11", "e.ts", { kind: "moved", fromDisplayPath: "d.ts" }),
    ].map((entry) => ({ runId: "7", change: entry })),
  );
  assert.deepEqual(
    files.map(
      ({ key, displayPath, fromDisplayPath, kind, partial, changes }) => [
        key,
        displayPath,
        fromDisplayPath,
        kind,
        partial,
        changes.map((entry) => entry.change.id),
      ],
    ),
    [
      ["c1", "lib/a.ts", "a.ts", "moved", true, ["c1", "c3", "c4", "c7"]],
      ["c2", "b.ts", null, "created_and_deleted", false, ["c2", "c6"]],
      ["c5", "a.ts", null, "created", false, ["c5"]],
      ["c8", "c.ts", null, "modified", false, ["c8", "c9"]],
      // Moved away and back again: it is where it was.
      ["c10", "e.ts", null, "modified", false, ["c10", "c11"]],
    ],
  );
  const orders = ["10", "9", "18446744073709551615", "2"].map((order) => ({
    order,
  }));
  assert.deepEqual(
    orderedFileChanges(orders).map(({ order }) => order),
    ["2", "9", "10", "18446744073709551615"],
  );
});

test("each file shows once what its changes come to", async () => {
  const client = host({
    c1: ready("--- a/a.ts\n+++ b/a.ts\n@@ -4,3 +4,3 @@\n x\n-old\n+mid\n y\n"),
    c3: ready("--- a/a.ts\n+++ b/a.ts\n@@ -4,3 +4,3 @@\n x\n-mid\n+new\n y\n"),
    c2: ready(`@@ -0,0 +1,30 @@\n${"+line\n".repeat(30)}`),
    c4: ready("@@ -1,2 +0,0 @@\n-gone\n-too\n"),
  });
  show({
    client,
    runs: [
      run("7", [
        change("c1", "src/a.ts"),
        change("c2", "b.md", {
          kind: "created",
          beforeBytes: "0",
          afterBytes: "150",
        }),
        change("c3", "src/a.ts"),
        change("c4", "old.ts", { kind: "deleted", afterBytes: "0" }),
        change("c5", "logo.png", { diffAvailable: false, afterBytes: "9" }),
        change("c6", "data.txt", { diffAvailable: false, diffComplete: false }),
        change("c7", "lib/moved.ts", {
          kind: "moved",
          fromDisplayPath: "moved.ts",
          diffAvailable: false,
        }),
      ]),
    ],
    scope: "7",
  });
  await waitFor(() => assert.equal(totals(), "31 lines added, 3 removed"));
  await waitFor(() => assert.equal(lines().length, 24));
  assert.equal(text(".file-changes-toolbar h3"), "6 files");
  assert.deepEqual(names(), [
    "src/a.ts",
    "b.md",
    "old.ts",
    "logo.png",
    "data.txt",
    "lib/moved.ts",
  ]);
  // One number to a line, a sign, and nothing of how a diff is written.
  assert.deepEqual(lines(file("src/a.ts")), [
    "4  x",
    "5 −old",
    "5 +new",
    "6  y",
  ]);
  assert.equal(
    file("src/a.ts").querySelector(".file-change-gap").textContent,
    "3 unchanged lines",
  );
  assert.equal(/@@|---|\+\+\+/.test(text(".file-changes")), false);
  // A new file reads as a file, and starts with its first lines.
  const created = file("b.md");
  assert.equal(lines(created).length, 20);
  assert.equal(lines(created)[0], "1  line");
  assert.equal(created.querySelectorAll('[data-kind="added"]').length, 0);
  const rest = created.querySelector(".file-change-rest");
  assert.equal(rest.textContent, "Show 10 more lines");
  await click(rest);
  assert.equal(lines(file("b.md")).length, 30);
  assert.equal(file("b.md").querySelector(".file-change-rest") === null, true);
  // A deleted one starts folded, and has nothing to open.
  const gone = file("old.ts").querySelector(".file-change-toggle");
  assert.equal(gone.getAttribute("aria-expanded"), "false");
  assert.equal(lines(file("old.ts")).length, 0);
  assert.equal(
    file("old.ts").querySelector(".file-change-open") === null,
    true,
  );
  await click(gone);
  assert.deepEqual(lines(file("old.ts")), ["1 −gone", "2 −too"]);
  const note = (path) =>
    file(path).querySelector(".file-changes-note").textContent;
  assert.equal(note("logo.png"), t("file_changes.note.no_lines_open"));
  assert.equal(note("data.txt"), t("file_changes.note.not_recorded"));
  assert.equal(note("lib/moved.ts"), t("file_changes.note.moved"));
  assert.equal(
    file("lib/moved.ts").querySelector(".file-change-place").textContent,
    "Moved from moved.ts",
  );
});

test("what stands between two parts is said, and lines without a place are kept", async () => {
  const client = host({
    c1: replaced("a", "b"),
    c2: replaced("c", "d", 9),
    c3: ready("@@ -1 +1 @@\n-d\n+KEY=***\n", { redacted: true }),
    c4: ready("@@ -1,9 +1,9 @@\n-half\n+line\n", { complete: false }),
  });
  show({
    client,
    runs: [
      run("7", [
        change("c1", "a.txt", { afterBytes: "11" }),
        change("c2", "a.txt", { beforeBytes: "20", afterBytes: "21" }),
        change("c3", "a.txt", { beforeBytes: "21", afterBytes: "22" }),
        change("c4", "a.txt", { beforeBytes: "22" }),
      ]),
    ],
    scope: "7",
  });
  await waitFor(() => assert.equal(lines().length, 8));
  assert.deepEqual(
    all(".file-change-between").map((entry) => entry.textContent),
    [
      t("file_changes.after.other_change"),
      t("file_changes.after.next_change"),
      t("file_changes.after.next_change"),
    ],
  );
  assert.deepEqual(
    all(".file-changes-note").map((entry) => entry.textContent),
    [t("file_changes.note.redacted"), t("file_changes.note.incomplete")],
  );
  assert.deepEqual(lines().slice(-2), ["-half", "+line"]);
});

test("a change that cannot be read says why, and only what may work is retried", async () => {
  const answers = {
    c1: new Error("no answer"),
    c2: { status: "unavailable", reason: "capacity", content: "" },
    c3: { status: "unavailable", reason: "missing", content: "" },
    c4: { status: "unavailable", reason: "corrupt", content: "" },
    c5: replaced("a", "b"),
  };
  const client = host(answers);
  show({
    client,
    runs: [
      run(
        "7",
        [1, 2, 3, 4, 5].map((id) => change(`c${id}`, `${id}.txt`)),
      ),
    ],
    scope: "7",
  });
  await waitFor(() => assert.equal(lines().length, 2));
  const note = (path) =>
    file(path).querySelector(".file-changes-note p").textContent;
  assert.deepEqual(
    [1, 2, 3, 4].map((id) => note(`${id}.txt`)),
    ["failed", "capacity", "missing", "corrupt"].map((reason) =>
      t(`file_changes.note.${reason}`),
    ),
  );
  const retry = (path) => file(path).querySelector(".file-changes-note button");
  assert.deepEqual(
    [1, 2, 3, 4].map((id) => retry(`${id}.txt`) !== null),
    [true, true, false, false],
  );
  // Some lines may still come: there is no sum of the others.
  assert.equal(totals(), null);
  answers.c1 = replaced("c", "d");
  await click(retry("1.txt"));
  await waitFor(() => assert.equal(lines().length, 4));
  answers.c2 = replaced("e", "f");
  await click(retry("2.txt"));
  await waitFor(() => assert.equal(totals(), "3 lines added, 3 removed"));
  assert.deepEqual(
    client.named("diff").map(({ args }) => args[2]),
    ["c1", "c2", "c3", "c4", "c5", "c1", "c2"],
  );
});

test("turns outside the loaded history come from the Host, page by page", async () => {
  const client = host({
    c1: replaced("a", "b"),
    c2: replaced("x", "y"),
    c3: replaced("x", "z"),
    c5: replaced("b", "c"),
  });
  const manifest = manifestOf(["1"], ["2"], ["3", ""], ["7"], ["8"]);
  const picked = [];
  const view = show({
    client,
    manifest,
    runs: [run("7", [change("c5", "a.txt")]), run("8", [])],
    scope: "7",
    onScopeChange: (scope) => picked.push(scope),
  });
  // The turn is loaded, so it shows without waiting for the list.
  await waitFor(() => assert.equal(lines().length, 2));
  assert.deepEqual(client.named("changes")[0].args, ["3", null]);
  assert.equal(panel.listState, "unread");
  assert.deepEqual(panel.turns, [{ runId: "7", fileCount: 1 }]);
  await act(async () =>
    client.named("changes")[0].resolve({
      runs: [{ runId: "1", changes: [change("c1", "a.txt")] }],
      next: { runId: "1", order: "1" },
    }),
  );
  assert.deepEqual(client.named("changes")[1].args, [
    "3",
    { runId: "1", order: "1" },
  ]);
  await act(async () =>
    client.named("changes")[1].resolve({
      runs: [
        { runId: "1", changes: [change("c2", "b.txt")] },
        { runId: "3", changes: [change("c3", "c.txt")] },
        { runId: "7", changes: [change("c5", "a.txt")] },
      ],
      next: null,
    }),
  );
  assert.equal(panel.listState, "read");
  assert.deepEqual(panel.turns, [
    { runId: "1", fileCount: 2 },
    { runId: "3", fileCount: 1 },
    { runId: "7", fileCount: 1 },
  ]);
  // Each turn by what was said and when, the newest first. The retry has no
  // message of its own.
  await click(document.querySelector(".file-changes-scope"));
  await waitFor(() => assert.equal(all('[role="option"]').length, 4));
  const options = all('[role="option"]').map((option) => option.textContent);
  assert.equal(options[0], t("file_changes.scope.all"));
  assert.deepEqual(
    options.slice(1).map((option) => option.match(/message \d/)[0]),
    ["message 7", "message 2", "message 1"],
  );
  assert.ok(options.slice(1).every((option) => /2026/.test(option)));
  assert.match(options[3], /2 files$/);
  // What does not fit is said while pointing at it, wherever in the option.
  assert.deepEqual(
    all('[role="option"]').map((option) => [
      option.title,
      option.querySelectorAll("[title]").length,
    ]),
    [
      ["", 0],
      ["message 7", 0],
      ["message 2", 0],
      ["message 1", 0],
    ],
  );
  assert.equal(
    document.querySelector(".file-changes-scope").title,
    "message 7",
  );
  // The mark of the chosen one is in the text color: the accent does not
  // show on the dark theme's selected row.
  const chosen = document.querySelector('[role="option"][data-selected]');
  assert.equal(chosen.title, "message 7");
  assert.match(
    chosen.querySelector(".selection-menu-indicator").className,
    /ui-content-primary/,
  );
  await userEvent.setup({ document }).keyboard("{Home}{Enter}");
  assert.deepEqual(picked, [null]);

  // Every turn: a.txt is one file across the first and the seventh.
  await view.update({ scope: null });
  assert.deepEqual(names(), ["a.txt", "b.txt", "c.txt"]);
  await waitFor(() => assert.deepEqual(lines(file("a.txt")), ["1 −a", "1 +c"]));
  assert.equal(client.named("changes").length, 2);

  // A turn that is not loaded has other content now: the list is read again,
  // and what was listed stays until then.
  await view.update({
    manifest: manifestOf(["1"], ["2"], ["3", "", "2"], ["7"], ["8"]),
  });
  assert.equal(client.named("changes").length, 3);
  assert.deepEqual(names(), ["a.txt", "b.txt", "c.txt"]);
  await act(async () =>
    client.named("changes")[2].resolve({ runs: [], next: null }),
  );
  assert.deepEqual(names(), ["a.txt"]);
  assert.equal(client.named("changes").length, 3);
});

test("a list that cannot be read holds up only what needs it", async () => {
  const client = host({ c5: replaced("b", "c") });
  const manifest = manifestOf(["1"], ["7"]);
  const view = show({
    client,
    manifest,
    runs: [run("7", [change("c5", "a.txt")])],
    scope: null,
  });
  // Part of every turn is not every turn.
  assert.equal(text(".file-changes-scroller"), t("file_changes.loading"));
  await act(async () => client.named("changes")[0].reject(new Error("lost")));
  assert.equal(
    text(".file-changes-scroller p"),
    t("file_changes.scope.failed"),
  );
  await view.update({ scope: "7" });
  await waitFor(() => assert.equal(lines().length, 2));
  // It is asked again when the user says so, and not before.
  assert.equal(client.named("changes").length, 1);
  await view.update({ scope: null });
  await click(document.querySelector(".file-changes-scroller button"));
  await waitFor(() => assert.equal(client.named("changes").length, 2));
  await act(async () =>
    client.named("changes")[1].resolve({
      runs: [{ runId: "1", changes: [change("c1", "z.txt")] }],
      next: null,
    }),
  );
  assert.deepEqual(names(), ["z.txt", "a.txt"]);
});

test("a turn that leaves the loaded history keeps what it showed", async () => {
  const client = host({ c5: replaced("b", "c") });
  const view = show({
    client,
    manifest: manifestOf(["7"]),
    runs: [run("7", [change("c5", "a.txt")])],
    scope: "7",
  });
  await waitFor(() => assert.equal(lines().length, 2));
  assert.equal(client.named("changes").length, 0);
  await view.update({ runs: [], manifest: manifestOf(["7", "m", "2"], ["8"]) });
  assert.deepEqual(names(), ["a.txt"]);
  assert.equal(lines().length, 2);
  assert.equal(client.named("changes").length, 1);
  assert.equal(client.named("diff").length, 1);
});

test("a running turn adds to what is shown and takes nothing away", async () => {
  const answers = {
    c1: replaced("one", "two"),
    c3: ready("@@ -0,0 +1 @@\n+new\n"),
  };
  const client = host(answers);
  const first = change("c1", "a.txt");
  const running = (changes) => [run("7", changes, { terminal: null })];
  const view = show({ client, runs: running([first]), scope: "7" });
  await waitFor(() => assert.equal(lines().length, 2));
  const toggle = file("a.txt").querySelector(".file-change-toggle");
  await click(toggle);
  await click(toggle);
  // The change is listed before its lines are recorded.
  const second = change("c2", "a.txt", { diffAvailable: false });
  await view.update({ runs: running([first, second]) });
  assert.deepEqual(lines(), ["1 −one", "1 +two"]);
  assert.equal(totals(), null);
  assert.equal(all(".file-changes-note").length, 0);
  await view.update({
    runs: running([
      first,
      { ...second, diffAvailable: true },
      change("c3", "b.txt", { kind: "created", beforeBytes: "0" }),
    ]),
  });
  assert.deepEqual(lines().slice(0, 2), ["1 −one", "1 +two"]);
  await act(async () =>
    client.named("diff").at(-2).resolve(replaced("two", "three")),
  );
  await waitFor(() =>
    assert.deepEqual(lines(), ["1 −one", "1 +three", "1  new"]),
  );
  assert.equal(totals(), "2 lines added, 1 removed");
  // The same elements throughout: the page was not built anew.
  assert.equal(
    toggle === file("a.txt").querySelector(".file-change-toggle"),
    true,
  );
  // Folded, the file stays folded as it changes.
  await click(toggle);
  answers.c4 = replaced("three", "four");
  await view.update({
    runs: running([
      first,
      { ...second, diffAvailable: true },
      change("c3", "b.txt", { kind: "created", beforeBytes: "0" }),
      change("c4", "a.txt"),
    ]),
  });
  await waitFor(() => assert.equal(client.named("diff").length, 4));
  assert.equal(toggle.getAttribute("aria-expanded"), "false");
});

test("a change of a running turn that records no lines says so after a while", async (ctx) => {
  ctx.mock.timers.enable({ apis: ["setTimeout", "Date"], now: 1_000 });
  const client = host();
  show({
    client,
    runs: [
      run("7", [change("c1", "a.txt", { diffAvailable: false })], {
        terminal: null,
      }),
    ],
    scope: "7",
  });
  assert.equal(text(".file-changes-note"), t("file_changes.loading"));
  await act(async () => ctx.mock.timers.tick(2_000));
  assert.equal(text(".file-changes-note"), t("file_changes.note.not_recorded"));
  assert.equal(client.asked.length, 0);
});

test("an answer to an earlier opening is dropped, and nothing is read out of sight", async () => {
  const client = host();
  const runs = [run("7", [change("c1", "a.txt")])];
  const view = show({ client, runs, scope: "7", showing: false });
  assert.equal(client.asked.length, 0);
  await view.update({ showing: true });
  assert.equal(client.asked.length, 1);
  await act(async () => panel.clear());
  // The security epoch moved: it is asked again, under the new one.
  assert.equal(client.asked.length, 2);
  await act(async () => client.asked[0].resolve(replaced("old", "epoch")));
  assert.equal(lines().length, 0);
  await act(async () => client.asked[1].resolve(replaced("new", "epoch!")));
  assert.equal(lines().length, 2);
  await view.update({ opened: false });
  await view.update({ opened: true, ready: false });
  assert.equal(client.asked.length, 2);
  await view.update({ ready: true });
  assert.equal(client.asked.length, 3);
});

test("a slow answer holds up its own file only", async () => {
  const client = host({ c1: replaced("a", "b") });
  show({
    client,
    runs: [run("7", [change("c1", "a.txt"), change("c2", "b.txt")])],
    scope: "7",
  });
  await waitFor(() => assert.equal(lines().length, 2));
  assert.equal(text(".file-changes-note"), t("file_changes.loading"));
  assert.equal(totals(), null);
  await act(async () => client.asked[1].resolve(replaced("c", "d")));
  assert.equal(lines().length, 4);
  assert.equal(totals(), "2 lines added, 2 removed");
});

test("files in view are read first and shown when they come near", async () => {
  const observers = new Set();
  globalThis.IntersectionObserver = class {
    constructor(callback, options) {
      Object.assign(this, { callback, options });
    }
    observe(element) {
      this.element = element;
      observers.add(this);
    }
    disconnect() {
      observers.delete(this);
    }
  };
  const near = (path) =>
    act(async () => {
      for (const observer of [...observers])
        if (observer.element.getAttribute("aria-label") === path)
          observer.callback([{ isIntersecting: true }]);
    });
  try {
    const client = host();
    const many = Array.from({ length: 30 }, (_, index) =>
      change(`c${index + 1}`, `${index + 1}.txt`),
    );
    show({ client, runs: [run("7", many)], scope: "7" });
    // A round of the first ones, then the one in view before the others.
    assert.equal(client.asked.length, 8);
    await near("25.txt");
    await act(async () => {
      for (const { resolve } of client.asked) resolve(replaced("a", "b"));
    });
    assert.equal(client.asked.length, 16);
    assert.equal(client.asked[8].args[2], "c25");
    // Read, but only a place for the lines until they come near.
    assert.equal(lines(file("1.txt")).length, 0);
    assert.equal(
      file("1.txt").querySelector(".file-change-body > div").style.height,
      "63px",
    );
    await near("1.txt");
    assert.equal(lines(file("1.txt")).length, 2);
    assert.equal(lines(file("2.txt")).length, 0);
    const [observer] = observers;
    assert.equal(
      observer.options.root.className.includes("file-changes-scroller"),
      true,
    );
  } finally {
    cleanup();
    delete globalThis.IntersectionObserver;
  }
});

test("files fold with the pointer, the keyboard and all at once", async () => {
  const client = host({ c1: replaced("a", "b"), c2: replaced("c", "d") });
  show({
    client,
    runs: [run("7", [change("c1", "a.txt"), change("c2", "b.txt")])],
    scope: "7",
  });
  await waitFor(() => assert.equal(lines().length, 4));
  const expanded = () =>
    all(".file-change-toggle").map((toggle) =>
      toggle.getAttribute("aria-expanded"),
    );
  await click(all(".file-change-toggle")[0]);
  assert.deepEqual(expanded(), ["false", "true"]);
  assert.equal(lines().length, 2);
  const foldAll = () =>
    document.querySelector(".file-changes-toolbar .file-changes-action");
  assert.equal(
    foldAll().getAttribute("aria-label"),
    t("file_changes.collapse_all"),
  );
  await click(foldAll());
  assert.deepEqual(expanded(), ["false", "false"]);
  assert.equal(
    foldAll().getAttribute("aria-label"),
    t("file_changes.expand_all"),
  );
  await click(foldAll());
  assert.deepEqual(expanded(), ["true", "true"]);
  // Native buttons: Enter and Space work without anything of ours.
  assert.ok(all(".file-change-toggle").every(({ type }) => type === "button"));
});

test("the review goes to a file by any path it had, and unfolds it", async () => {
  const client = host({ c1: replaced("a", "b") });
  show({
    client,
    runs: [
      run("7", [
        change("c0", "first.txt", { diffAvailable: false }),
        change("c1", "a.txt"),
        change("c2", "b.txt", {
          kind: "moved",
          fromDisplayPath: "a.txt",
          diffAvailable: false,
        }),
      ]),
    ],
    scope: "7",
  });
  await waitFor(() => assert.equal(lines().length, 2));
  const toggle = file("b.txt").querySelector(".file-change-toggle");
  await click(toggle);
  const scroller = document.querySelector(".file-changes-scroller");
  scroller.getBoundingClientRect = () =>
    new dom.window.DOMRect(0, 50, 300, 200);
  file("b.txt").getBoundingClientRect = () =>
    new dom.window.DOMRect(0, 350, 300, 400);
  await act(async () => panel.focusFile("a.txt"));
  assert.equal(toggle.getAttribute("aria-expanded"), "true");
  assert.equal(document.activeElement === toggle, true);
  assert.equal(scroller.scrollTop, 300);
  assert.equal(panel.focus, null);
});

test("a file opens beside the review and offers the shared file menu", async () => {
  const opened = [];
  const registered = [];
  const client = host({ c1: replaced("a", "b") });
  const runs = [
    run("7", [
      change("c1", "docs/a.txt", { outputRegistrationAdmitted: true }),
      change("c2", "gone.txt", { kind: "deleted", diffAvailable: false }),
    ]),
  ];
  const view = show(
    {
      client,
      runs,
      scope: "7",
      onOpenFile: (path) => opened.push(path),
      menuFile: ({ displayPath }) => ({
        target: displayPath,
        displayPath,
        register: async () => {
          registered.push(displayPath);
          return { message: "outputs.state.registered" };
        },
      }),
    },
    (review) =>
      createElement(
        FileMenuProvider,
        {
          value: {
            connected: true,
            canReference: true,
            perform: async () => null,
          },
        },
        createElement(FileMenuScope, null, review),
      ),
  );
  const open = () => file("docs/a.txt").querySelector(".file-change-open");
  assert.equal(open().getAttribute("aria-label"), "Open docs/a.txt");
  await click(open());
  assert.deepEqual(opened, ["docs/a.txt"]);
  const toggle = (path) => file(path).querySelector(".file-change-toggle");
  await act(async () =>
    fireEvent.contextMenu(toggle("docs/a.txt"), { clientX: 5, clientY: 5 }),
  );
  await waitFor(() => assert.equal(all('[role="menuitem"]').length, 6));
  const register = all('[role="menuitem"]').at(-1);
  assert.equal(register.textContent, t("outputs.register"));
  await click(register);
  await waitFor(() =>
    assert.equal(text(".file-menu-status"), t("outputs.state.registered")),
  );
  assert.deepEqual(registered, ["docs/a.txt"]);
  // Nothing is left to act on, and a session that is away takes nothing.
  assert.equal(toggle("gone.txt").hasAttribute("aria-keyshortcuts"), false);
  await view.update({ ready: false });
  assert.equal(open().disabled, true);
  assert.equal(toggle("docs/a.txt").hasAttribute("aria-keyshortcuts"), false);
});

const rowsOf = (content) => diffRows(parseRecordedDiff(content).hunks);
const marked = (row) =>
  row.marks.map(([start, end]) => row.text.slice(start, end));

test("the words that changed are marked in lines that belong together", () => {
  const rows = rowsOf(
    [
      "@@ -1,4 +1,4 @@",
      "-    with path.open() as file:",
      '-totals[row["区域"]] += int(row["金额"])',
      '+    with path.open(encoding="utf-8") as file:',
      '+region = row["区域"]',
      '+totals[region] = totals.get(region, 0) + int(row["金额"])',
      " end",
      "-something else entirely",
      "",
    ].join("\n"),
  );
  assert.deepEqual(
    rows.map((row) => [row.kind, row.line, marked(row)]),
    [
      ["removed", 1, []],
      ["removed", 2, ['row["区域"]] +']],
      ["added", 1, ['encoding="utf-8"']],
      ["added", 2, []],
      ["added", 3, ["region", "totals.get(region, 0) + "]],
      ["unchanged", 4, []],
      ["removed", 4, []],
    ],
  );
});

test("large and unlike lines are not marked", () => {
  const long = "x".repeat(600);
  for (const [before, after] of [
    [`${long} one`, `${long} two`],
    ["return a + b", "import json"],
  ])
    assert.deepEqual(
      rowsOf(`@@ -1 +1 @@\n-${before}\n+${after}\n`).flatMap(marked),
      [],
    );
});

test("colors follow what runs over lines, and marks cut them without loss", () => {
  const { hunks } = parseRecordedDiff(
    '@@ -1,4 +1,4 @@\n """Text that\n-ends here"""\n+goes on"""\n x = 1\n # note\n',
  );
  const [{ before, after }] = highlightHunks(hunks, "python", highlightSource);
  const classes = (line) => line.map(({ className }) => className);
  assert.match(classes(before[1])[0], /string/);
  assert.match(classes(after[1])[0], /string/);
  assert.match(classes(after[2]).at(-1), /number/);
  assert.match(classes(after[3])[0], /comment/);
  const cut = markSegments(after[1], [
    [0, 4],
    [5, 7],
  ]);
  assert.equal(cut.map((segment) => segment.text).join(""), 'goes on"""');
  assert.deepEqual(
    cut.filter((segment) => segment.marked).map((segment) => segment.text),
    ["goes", "on"],
  );
  // A grammar that fails leaves the lines as they are.
  assert.deepEqual(
    highlightHunks(hunks, "python", () => {
      throw new Error("grammar");
    }),
    [null],
  );
});

test("the colors of a comparison are tokens, and every text on them reads", async () => {
  const source = (path) => readFile(join("frontend/src", path), "utf8");
  for (const path of [
    "file-changes.css",
    "FileChangesView.tsx",
    "FileChangeSection.tsx",
    "FileChangeLines.tsx",
  ])
    assert.equal(
      /#[0-9a-f]{3,8}\b|rgba?\(|purple|--metask-/i.test(
        await source(`features/task-panel/${path}`),
      ),
      false,
      `${path} has a color of its own`,
    );
  const css = await source("styles/metask-tokens.css");
  const block = (start) => css.slice(css.indexOf(start)).split("\n}")[0];
  const tokens = (text) =>
    Object.fromEntries(
      [...text.matchAll(/--([a-z0-9-]+):\s*([^;]+);/g)].map(
        ([, name, value]) => [name, value.trim()],
      ),
    );
  const light = tokens(block(":root {"));
  const themes = {
    light,
    dark: { ...light, ...tokens(block('[data-theme="dark"],')) },
  };
  const luminance = (color) => {
    const [red, green, blue] = [1, 3, 5].map((at) => {
      const value = parseInt(color.slice(at, at + 2), 16) / 255;
      return value <= 0.04045
        ? value / 12.92
        : ((value + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
  };
  for (const [theme, values] of Object.entries(themes)) {
    const color = (name) => {
      const value = values[name];
      const alias = /^var\(--([a-z0-9-]+)\)$/.exec(value);
      const found = alias ? color(alias[1]) : value;
      assert.match(found, /^#[0-9a-f]{6}$/, `${name} in ${theme}`);
      return found;
    };
    const reads = (text, surface) => {
      const [high, low] = [
        luminance(color(text)),
        luminance(color(surface)),
      ].sort((left, right) => right - left);
      const contrast = (high + 0.05) / (low + 0.05);
      assert.ok(
        contrast >= 4.5,
        `${theme}: ${text} on ${surface} is ${contrast.toFixed(2)}`,
      );
    };
    const words = [
      "ui-content-primary",
      "ui-syntax-keyword",
      "ui-syntax-string",
      "ui-syntax-comment",
      "ui-syntax-punctuation",
    ];
    for (const side of ["added", "removed"]) {
      for (const word of words)
        for (const part of ["surface", "mark"])
          reads(word, `ui-diff-${side}-${part}`);
      for (const surface of [
        `ui-diff-${side}-surface`,
        "ui-surface-panel",
        "ui-surface-canvas",
        "ui-surface-content",
      ])
        reads(`ui-diff-${side}-ink`, surface);
    }
    for (const word of [...words, "ui-content-muted"]) {
      reads(word, "ui-surface-canvas");
      reads(word, "ui-surface-content");
    }
    reads("ui-content-muted", "ui-surface-panel");
  }
});
