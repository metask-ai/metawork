// The one line a working turn shows between two texts: what it is about, how
// long its words stay, what it says once the work ended, and how it looks.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { processToolKinds } from "../frontend/src/contracts/contracts.ts";
import {
  failureReadMs,
  failureShownMs,
  liveTarget,
  paceLine,
  stepReadMs,
  workingDelayMs,
} from "../frontend/src/features/tasks/live-line.ts";
import { translate } from "../frontend/src/i18n/runtime.ts";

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
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
const { act, cleanup, render } = await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { RunStage, RunStageAnnouncement } = await vite.ssrLoadModule(
  "/src/features/tasks/RunProcess.tsx",
);
const { groupSummary, stepText, stepWords, summaryText } =
  await vite.ssrLoadModule("/src/features/tasks/process-words.ts");
test.after(() => vite.close());
test.afterEach(() => cleanup());

const locales = ["en-US", "zh-CN"];
const say =
  (locale) =>
  (id, values = {}) =>
    translate(locale, id, values);

function step(order, kind = "read", target = `${order}.txt`) {
  return { order, kind, target, connectorNamespace: null };
}
function group(overrides = {}) {
  return {
    afterOutputCount: 0,
    firstOrder: "1",
    lastOrder: "1",
    tools: {},
    completed: {},
    changedFiles: [],
    lastTool: null,
    failed: 0,
    unfinished: 0,
    thinking: 0,
    thinkingElapsedMs: "0",
    runningCount: 0,
    running: null,
    ...overrides,
  };
}

// --- What the line is about.

function target(activity, overrides = {}) {
  const { segments = [], current = null, ...flags } = overrides;
  return liveTarget({
    presentation: { active: activity !== null, activity },
    synchronized: true,
    requestingStop: false,
    reviewingPermission: false,
    segments,
    current,
    ...flags,
  });
}
const reading = group({
  runningCount: 3,
  running: { ...step("4"), startedAtMs: "900" },
});
const failedLast = group({ lastTool: { ...step("5"), state: "failed" } });

test("the line follows the Host's activity, and a state of the turn itself comes before any step", () => {
  assert.equal(target(null), null);
  const tools = { kind: "executing_tools", inFlight: "3" };
  assert.deepEqual(target(tools, { segments: [group(), reading, group()] }), {
    kind: "step",
    step: step("4"),
    others: 2,
    startedAtMs: "900",
  });
  // A batch between two calls, or one whose record has not come.
  assert.deepEqual(target(tools, { segments: [group()] }), { kind: "working" });
  for (const kind of ["waiting_model", "thinking", "writing_response"])
    assert.deepEqual(target({ kind }), { kind: "working" });
  for (const [activity, message] of [
    [{ kind: "queued" }, "run.activity.queued"],
    [{ kind: "starting" }, "run.activity.starting"],
    [{ kind: "compacting_context" }, "run.activity.compacting_context"],
    [{ kind: "finalizing" }, "run.activity.finishing"],
    [{ kind: "waiting_user" }, "run.activity.waiting_user"],
    [{ kind: "stopping" }, "task.phase.stopping"],
  ])
    assert.deepEqual(target(activity, { current: failedLast }), {
      kind: "state",
      message,
    });
  assert.deepEqual(
    target({ kind: "retrying_provider", attempt: "2", max: "5", delayMs: "0" }),
    {
      kind: "state",
      message: "run.activity.retrying_provider",
      retry: { attempt: "2", max: "5", delayMs: "0" },
    },
  );
  const requested = { segments: [reading], requestingStop: true };
  assert.equal(
    target(tools, requested).message,
    "run.activity.requesting_stop",
  );
  // Lost touch is said over all of it: nothing else is known to hold.
  for (const activity of [
    tools,
    { kind: "stopping" },
    { kind: "waiting_user" },
  ])
    assert.equal(
      target(activity, { ...requested, synchronized: false }).message,
      "run.activity.unsynchronized",
    );
});

test("handing a file over takes no words of its own: its card says it", () => {
  const delivering = group({
    runningCount: 1,
    running: { ...step("7", "deliver_file", "site/index.html") },
    lastTool: {
      ...step("7", "deliver_file", "site/index.html"),
      state: "running",
    },
  });
  assert.deepEqual(
    target(
      { kind: "executing_tools", inFlight: "1" },
      { segments: [delivering], current: delivering },
    ),
    { kind: "working" },
  );
});

test("a request the automatic reviewer has does not say it waits for the user", () => {
  const waiting = { kind: "waiting_user" };
  assert.equal(target(waiting).message, "run.activity.waiting_user");
  assert.deepEqual(target(waiting, { reviewingPermission: true }), {
    kind: "working",
  });
});

test("a failure is the line's only while it is the last thing that happened there", () => {
  const model = { kind: "waiting_model" };
  assert.deepEqual(target(model, { current: failedLast }), {
    kind: "failed",
    step: step("5"),
  });
  // Another call of its batch goes on, or the work above a text failed.
  assert.deepEqual(
    target(model, { current: { ...failedLast, runningCount: 1 } }),
    { kind: "working" },
  );
  assert.deepEqual(target(model, { segments: [failedLast] }), {
    kind: "working",
  });
  // Neither does an older record, which says nothing of its last call.
  assert.deepEqual(target(model, { current: group({ failed: 1 }) }), {
    kind: "working",
  });
});

// --- How long its words stay.

const read = (order) => ({
  kind: "step",
  step: step(order),
  others: 0,
  startedAtMs: null,
});
const failure = (order) => ({ kind: "failed", step: step(order) });
const working = { kind: "working" };
const state = (message) => ({ kind: "state", message });
const waitingUser = state("run.activity.waiting_user");
const stopping = state("task.phase.stopping");
const label = (shown) =>
  shown.kind === "working"
    ? "working"
    : shown.kind === "state"
      ? shown.message.split(".").at(-1)
      : `${shown.kind === "failed" ? "failed " : ""}${shown.step.order}`;

/** What the line says from when, as wants come at the given times. */
function play(...wants) {
  const [[start, first], ...rest] = wants;
  let shown = {
    target: first,
    since: start,
    told: first.kind === "failed" ? first.step.order : null,
  };
  const said = [[start, label(first)]];
  let want = first;
  let since = start;
  const events = [...rest];
  let due = null;
  const look = (now) => {
    const next = paceLine(shown, want, since, now);
    if (next.shown !== shown) {
      said.push([now, label(next.shown.target)]);
      shown = next.shown;
      // What shows now may have a time of its own, as the view asks again.
      return look(now);
    }
    due = next.again;
    assert.ok(due === null || due > now, "the line waits for a time to come");
  };
  look(start);
  for (let guard = 0; events.length || due !== null; guard += 1) {
    assert.ok(guard < 100, "the line settles");
    if (events.length && (due === null || events[0][0] <= due)) {
      [since, want] = events[0];
      look(events.shift()[0]);
    } else look(due);
  }
  return said;
}

test("each step's words stay long enough to be read, and the newest follows them", () => {
  assert.deepEqual(
    play([0, read("1")], [50, read("2")], [90, read("3")], [2000, read("4")]),
    [
      [0, "1"],
      // The second came and went while the first was read.
      [stepReadMs, "3"],
      [2 * stepReadMs, "4"],
    ],
  );
  // One that had its time gives way at once.
  assert.deepEqual(play([0, read("1")], [5000, read("2")]), [
    [0, "1"],
    [5000, "2"],
  ]);
});

test("between two steps the line keeps the last one's words for a moment instead of flashing", () => {
  assert.deepEqual(
    play([0, read("1")], [3000, working], [3400, read("2")], [6000, working]),
    [
      [0, "1"],
      [3400, "2"],
      [6000 + workingDelayMs, "working"],
    ],
  );
  assert.deepEqual(play([0, read("1")], [10, working]), [
    [0, "1"],
    [stepReadMs, "working"],
  ]);
  assert.deepEqual(play([0, working], [10, read("1")]), [
    [0, "working"],
    [10, "1"],
  ]);
});

test("a failure shows at once, has its time, and is told once", () => {
  assert.deepEqual(play([0, read("1")], [100, failure("1")]), [
    [0, "1"],
    [100, "failed 1"],
    [100 + failureShownMs, "working"],
  ]);
  assert.deepEqual(
    play([0, read("1")], [100, failure("1")], [200, read("2")]),
    [
      [0, "1"],
      [100, "failed 1"],
      [100 + failureReadMs, "2"],
    ],
  );
  // The next step came and went, or the user was asked: it is not news again.
  assert.deepEqual(
    play([0, failure("1")], [500, waitingUser], [900, failure("1")]),
    [
      [0, "failed 1"],
      [500, "waiting_user"],
      [900, "working"],
    ],
  );
});

test("waiting never puts words on screen that are not so: the turn's own states show and go at once", () => {
  const wants = [
    read("1"),
    read("2"),
    failure("2"),
    working,
    waitingUser,
    stopping,
  ];
  let schedules = 0;
  // Every order of four of them, at paces around every time the line keeps.
  for (const gap of [0, 40, 700, 1100, 1700, 3100])
    for (const a of wants)
      for (const b of wants)
        for (const c of wants)
          for (const d of wants) {
            const events = [a, b, c, d].map((want, i) => [i * gap, want]);
            const said = play(...events);
            schedules += 1;
            const at = (time) =>
              said.filter(([from]) => from <= time).at(-1)[1];
            for (const [i, [time, want]] of events.entries()) {
              // The last of those that came at one moment holds.
              if (events[i + 1]?.[0] === time) continue;
              const until = events[i + 1]?.[0] ?? time + 10_000;
              for (const now of [time, (time + until) / 2, until - 1])
                if (want.kind === "state") assert.equal(at(now), label(want));
                else
                  assert.ok(
                    !["waiting_user", "stopping"].includes(at(now)),
                    `${at(now)} while ${label(want)} holds`,
                  );
            }
            // Left alone, it says what is so.
            const settled = d.kind === "failed" ? "working" : label(d);
            assert.equal(said.at(-1)[1], settled);
          }
  assert.equal(schedules, 6 ** 5);
});

/** The page's clock in a test's hands. */
function heldClock(ctx) {
  let now = 1000;
  let timers = [];
  ctx.mock.method(performance, "now", () => now);
  ctx.mock.method(window, "setTimeout", (run, delay) => {
    timers.push({ run, at: now + delay });
    return timers.at(-1);
  });
  ctx.mock.method(window, "clearTimeout", (timer) => {
    timers = timers.filter((entry) => entry !== timer);
  });
  return (ms) =>
    act(() => {
      now += ms;
      const due = timers.filter(({ at }) => at <= now);
      timers = timers.filter(({ at }) => at > now);
      due.forEach(({ run }) => run());
    });
}
function localized(element, locale = "en-US") {
  return createElement(
    I18nContext.Provider,
    { value: { locale, setLocale() {}, t: say(locale) } },
    element,
  );
}
const stage = (wanted, locale) =>
  localized(
    createElement(RunStage, { target: wanted, connectorNames: new Map() }),
    locale,
  );

test("on screen a step waits its turn while stopping and lost touch never do", (ctx) => {
  const pass = heldClock(ctx);
  const view = render(stage(read("1")));
  const text = () => view.container.querySelector(".run-line-text");
  assert.equal(text().textContent, "Read 1.txt");
  pass(300);
  view.rerender(stage(read("2")));
  assert.equal(text().textContent, "Read 1.txt");
  pass(stepReadMs - 301);
  assert.equal(text().textContent, "Read 1.txt");
  pass(1);
  assert.equal(text().textContent, "Read 2.txt");
  // Right after it changed: none of them waits for the step to be read.
  view.rerender(stage(stopping));
  assert.equal(text().textContent, "Stopping");
  assert.equal(text().dataset.live, "true");
  view.rerender(stage(read("3")));
  assert.equal(text().textContent, "Read 3.txt");
  view.rerender(stage(state("run.activity.unsynchronized")));
  assert.equal(text().textContent, "Status not synchronized");
  // Nothing is known to go on, and nothing goes on without the user.
  assert.equal(text().dataset.live, "false");
  view.rerender(stage(waitingUser));
  assert.equal(text().textContent, "Waiting for you");
  assert.equal(text().dataset.live, "false");
});

test("a failed step keeps the sweep while the run continues", (ctx) => {
  const pass = heldClock(ctx);
  const view = render(stage(failure("1")));
  const live = () =>
    view.container.querySelector('.run-line-text[data-live="true"]');
  assert.ok(live().querySelector(".run-step-failed"));
  pass(failureShownMs);
  assert.equal(live().textContent, "Working");
});

test("words that only linger leave a file's name to its card at once", (ctx) => {
  const pass = heldClock(ctx);
  const at = (wanted, cards) =>
    localized(
      createElement(RunStage, {
        target: wanted,
        connectorNames: new Map(),
        cards: new Set(cards),
      }),
    );
  const written = {
    ...read("1"),
    step: step("1", "write", "E:/work/site/index.html"),
  };
  const view = render(at(written, []));
  const line = () => view.container.querySelector(".run-line-text").textContent;
  pass(100);
  view.rerender(at(working, []));
  assert.equal(line(), "Write index.html");
  view.rerender(at(working, ["site/index.html"]));
  assert.equal(line(), "Working");
  // What it does to that file now is news, and stays.
  const editing = { ...written, step: step("2", "edit", "site/index.html") };
  view.rerender(at(editing, ["site/index.html"]));
  assert.equal(line(), "Edit index.html");
});

test("a step's news beside its words shows without waiting: others at once, and how long it takes", (ctx) => {
  heldClock(ctx);
  const at = Date.now();
  const wanted = (others, seconds) => ({
    ...read("1"),
    others,
    startedAtMs: String(at - seconds * 1000),
  });
  const view = render(stage(wanted(0, 3)));
  const line = () => view.container.textContent;
  assert.equal(line(), "Read 1.txt");
  view.rerender(stage(wanted(2, 3)));
  assert.equal(line(), "Read 1.txt, 2 more at once");
  cleanup();
  const slow = render(stage(wanted(0, 75), "zh-CN"));
  assert.equal(slow.container.textContent, "读取 1.txt1:15");
  assert.match(
    slow.container.querySelector(".run-line-elapsed").textContent,
    /^1:15$/,
  );
});

test("a retry says which attempt comes, and its count moves without a new line", () => {
  const retry = (attempt, delayMs) => ({
    ...state("run.activity.retrying_provider"),
    retry: { attempt, max: "5", delayMs },
  });
  const view = render(stage(retry("1", "500")));
  const text = view.container.querySelector(".run-line-text");
  assert.equal(
    view.container.querySelector(".run-line-elapsed").textContent,
    "Attempt 1 of 5 · retrying in 500 ms",
  );
  view.rerender(stage(retry("2", "0")));
  assert.ok(view.container.querySelector(".run-line-text") === text);
  assert.equal(
    view.container.querySelector(".run-line-elapsed").textContent,
    "Attempt 2 of 5 · retrying now",
  );
});

test("a screen reader hears what a person may act on, never each step", () => {
  const announced = (wanted) =>
    localized(createElement(RunStageAnnouncement, { target: wanted }));
  const view = render(announced(working));
  const status = view.container.querySelector('[role="status"]');
  let changes = 0;
  const observer = new MutationObserver((records) => {
    changes += records.length;
  });
  observer.observe(status, {
    childList: true,
    characterData: true,
    subtree: true,
  });
  for (const wanted of [read("1"), read("2"), failure("2"), working]) {
    view.rerender(announced(wanted));
    assert.equal(status.textContent, "Working");
  }
  changes += observer.takeRecords().length;
  assert.equal(changes, 0);
  view.rerender(announced(waitingUser));
  assert.equal(status.textContent, "Waiting for you");
  observer.disconnect();
  // The line itself is no live region: its changes stay unread.
  cleanup();
  const line = render(stage(read("1"))).container;
  assert.ok(line.querySelector("[aria-live], [role]") === null);
});

// --- What it says.

test("a step is worded once, in both languages, for running and for done", () => {
  for (const locale of locales)
    for (const kind of processToolKinds) {
      const verb = translate(locale, `process.${kind}.step`);
      assert.notEqual(verb, `process.${kind}.step`);
      // No tense, no jargon that changes as the step ends.
      assert.doesNotMatch(verb, /^正在|^已|ing\b/u);
      const words = stepWords(step("1", kind, null), new Map(), say(locale));
      assert.equal(stepText(words).startsWith(verb), true);
    }
});

test("a step names what it works on the way a person would", () => {
  const cases = [
    ["write", "site/pages/index.html", "Write index.html", "写入 index.html"],
    ["bash", "npm test", "npm test", "npm test"],
    ["bash", null, "Run a command", "运行命令"],
    ["bash", "\n\nnpm test\nnpm run build", "npm test", "npm test"],
    [
      "web_fetch",
      "https://example.com/a/b?c=1",
      "Open example.com",
      "打开网页 example.com",
    ],
    [
      "web_search",
      "tea prices",
      "Search the web tea prices",
      "搜索网页 tea prices",
    ],
    // An internal id tells nobody anything.
    ["bash_output", "job-8f31", "Check command output", "查看命令输出"],
    ["kill_shell", "job-8f31", "Stop a command", "停止命令"],
    ["memory", "note-8f31", "Use memory", "读写记忆"],
    // Reading a separate Task is not starting another.
    ["other", "SeparateTask", "Use Separate task", "使用 另开的任务"],
  ];
  for (const [kind, on, english, chinese] of cases)
    for (const [locale, expected] of [
      ["en-US", english],
      ["zh-CN", chinese],
    ])
      assert.equal(
        stepText(stepWords(step("1", kind, on), new Map(), say(locale))),
        expected,
      );
  const long = stepWords(
    step("1", "bash", "x".repeat(4000)),
    new Map(),
    say("en-US"),
  );
  assert.equal(long.object.length, 161);
  assert.equal(long.full.length, 1025);
  assert.equal(
    stepWords(step("1", "edit", "src/app/a.ts"), new Map(), say("en-US")).full,
    "src/app/a.ts",
  );
});

const cardless = new Set();
function said(segment, cards = cardless) {
  return locales.map((locale) => {
    const summary = groupSummary(segment, cards, new Map(), say(locale));
    return summary && summaryText(summary.parts, say(locale));
  });
}
const done = (order, kind, on) => ({
  ...step(order, kind, on),
  state: "completed",
});

test("a finished stretch of work reads in one order, however its steps came", () => {
  const kinds = ["read", "bash", "web_search", "write"];
  const summaries = new Set();
  for (let turn = 0; turn < kinds.length; turn += 1) {
    const order = [...kinds.slice(turn), ...kinds.slice(0, turn)];
    const counts = Object.fromEntries(order.map((kind) => [kind, 2]));
    summaries.add(
      said(
        group({
          tools: counts,
          completed: counts,
          lastTool: done("8", order.at(-1), "x"),
        }),
      ).join(" | "),
    );
  }
  assert.deepEqual(
    [...summaries],
    [
      "2 files written · 2 commands run · 2 web searches · 2 files read" +
        " | 写入 2 个文件 · 运行 2 条命令 · 搜索网页 2 次 · 读取 2 个文件",
    ],
  );
});

test("changed files are named until their card names them", () => {
  const wrote = group({
    tools: { write: 2, edit: 1, deliver_file: 1 },
    completed: { write: 1, edit: 1, deliver_file: 1 },
    changedFiles: [
      { kind: "write", path: "site/index.html" },
      { kind: "edit", path: "site/style.css" },
    ],
    lastTool: done("4", "deliver_file", "site/index.html"),
  });
  assert.deepEqual(said(wrote), [
    "Write index.html · Edit style.css",
    "写入 index.html · 编辑 style.css",
  ]);
  assert.deepEqual(said(wrote, new Set(["site/index.html"])), [
    "1 file written · Edit style.css",
    "写入 1 个文件 · 编辑 style.css",
  ]);
  // Handing it over is the card: the line does not count it.
  assert.deepEqual(
    said(
      group({
        tools: { deliver_file: 1 },
        completed: { deliver_file: 1 },
        lastTool: done("1", "deliver_file", "site/index.html"),
      }),
    ),
    [null, null],
  );
});

test("one call reads as what it did, and a failure only where the work stopped on it", () => {
  const search = done("1", "web_search", "tea prices");
  assert.deepEqual(
    said(
      group({
        tools: { web_search: 1 },
        completed: { web_search: 1 },
        lastTool: search,
      }),
    ),
    ["Search the web tea prices", "搜索网页 tea prices"],
  );
  const mixed = {
    tools: { bash: 3 },
    completed: { bash: 2 },
    failed: 1,
  };
  assert.deepEqual(
    said(group({ ...mixed, lastTool: done("3", "bash", "npm test") })),
    ["2 commands run", "运行 2 条命令"],
  );
  assert.deepEqual(
    said(
      group({
        ...mixed,
        lastTool: {
          ...search,
          ...step("3", "bash", "npm test"),
          state: "failed",
        },
      }),
    ),
    [
      "2 commands run · npm test: didn't work",
      "运行 2 条命令 · npm test 没成功",
    ],
  );
  // Where the failed step reads right below with its reason, the line does
  // not say it too; a line that would say nothing else still does.
  const stopped = (value) => {
    const summary = groupSummary(
      group(value),
      cardless,
      new Map(),
      say("en-US"),
      true,
    );
    return summaryText(summary.parts, say("en-US"));
  };
  const failedTest = { ...step("3", "bash", "npm test"), state: "failed" };
  assert.equal(stopped({ ...mixed, lastTool: failedTest }), "2 commands run");
  assert.equal(
    stopped({ tools: { bash: 1 }, failed: 1, lastTool: failedTest }),
    "npm test: didn't work",
  );
  assert.equal(
    stopped({ ...mixed, failed: 0, unfinished: 1, lastTool: search }),
    "2 commands run",
  );
  // All it did failed, and the turn went on: it still says something stood.
  assert.deepEqual(
    said(
      group({
        tools: { bash: 2 },
        failed: 2,
        lastTool: done("3", "deliver_file", "a"),
      }),
    ),
    ["2 didn't work", "2 步没成功"],
  );
  assert.deepEqual(
    said(
      group({
        tools: { bash: 1, edit: 1 },
        completed: { bash: 1 },
        unfinished: 1,
        lastTool: { ...step("2", "edit", "a.ts"), state: "running" },
      }),
    ),
    ["1 command run · 1 unfinished", "运行 1 条命令 · 1 步没做完"],
  );
});

test("a stretch that was only thinking takes no line", () => {
  assert.deepEqual(said(group({ thinking: 2 })), [null, null]);
});

// --- How it looks.

const stylesheet = await readFile(
  new URL("../frontend/src/index.css", import.meta.url),
  "utf8",
);
/** Every rule about the line and its steps, with the media it holds in. */
function lineRules() {
  const css = stylesheet.replace(/\/\*[\s\S]*?\*\//g, "");
  const rules = [];
  const media = [];
  let start = 0;
  for (let at = 0; at < css.length; at += 1) {
    if (css[at] !== "{" && css[at] !== "}" && css[at] !== ";") continue;
    if (css[at] === "{") {
      const head = css.slice(start, at).trim();
      if (head.startsWith("@")) media.push(head);
      else {
        const end = css.indexOf("}", at);
        if (/\.run-(line|step|steps|stage|changed-file)\b/.test(head))
          rules.push({
            selectors: head.split(",").map((one) => one.trim()),
            body: css.slice(at + 1, end),
            media: media.at(-1) ?? null,
          });
        at = end;
      }
    } else if (css[at] === "}") media.pop();
    start = at + 1;
  }
  return rules;
}

test("the line is gray, and red only for what failed", () => {
  const rules = lineRules();
  assert.ok(rules.length > 15);
  const allowed =
    /^--(ui-content-(primary|secondary|muted)|ui-border|text-[a-z-]+)$/;
  for (const { selectors, body } of rules) {
    assert.doesNotMatch(body, /#[0-9a-f]{3,8}\b|\b(rgb|hsl|oklch)a?\(/i);
    for (const [, token] of body.matchAll(/var\((--[a-z0-9-]+)/g)) {
      if (token === "--ui-content-error")
        for (const selector of selectors) assert.match(selector, /failed/);
      else assert.match(token, allowed, selectors.join(", "));
    }
  }
});

test("someone who asked for less motion sees no sweep, no fade and no turn", () => {
  const rules = lineRules();
  const reduced = rules.filter(({ media }) =>
    media?.includes("prefers-reduced-motion: reduce"),
  );
  const moving = new Set();
  for (const { selectors, body, media } of rules) {
    if (media) continue;
    for (const property of ["animation", "transition"]) {
      if (!new RegExp(`(^|[;\\s])${property}:`).test(body)) continue;
      for (const selector of selectors) {
        moving.add(selector);
        assert.ok(
          reduced.some(
            (rule) =>
              rule.selectors.includes(selector) &&
              rule.body.includes(`${property}: none`),
          ),
          `${selector} keeps its ${property}`,
        );
      }
    }
  }
  assert.deepEqual(
    moving,
    new Set([
      ".run-line-body > .run-line-text",
      '.run-line-text[data-live="true"]',
      ".run-line-chevron",
    ]),
  );
  // Without the sweep its words must not stay see-through.
  const still = reduced.find(({ body }) => body.includes("background: none"));
  assert.match(still.body, /color: inherit/);
});
