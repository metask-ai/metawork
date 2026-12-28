import assert from "node:assert/strict";
import test from "node:test";

import { decodeWebPageEvent } from "../frontend/src/contracts/web-page.ts";
import {
  typedWebAddress,
  webPageAddress,
} from "../frontend/src/features/task-panel/web-page-address.ts";
import { webPageStage } from "../frontend/src/features/task-panel/web-page-area.ts";
import {
  isHtmlFile,
  isPdfFile,
  WebPages,
} from "../frontend/src/features/task-panel/web-pages.ts";

test("what the user types becomes an address only when it is one", () => {
  for (const [typed, address] of [
    ["example.com", "https://example.com/"],
    ["  example.com/a?b=1#c ", "https://example.com/a?b=1#c"],
    ["example.com:8443/a", "https://example.com:8443/a"],
    ["http://example.com", "http://example.com/"],
    ["HTTPS://Example.com/A", "https://example.com/A"],
    ["localhost", "http://localhost/"],
    ["localhost:5173/app", "http://localhost:5173/app"],
    ["127.0.0.1:3000", "http://127.0.0.1:3000/"],
    ["[::1]:3000", "http://[::1]:3000/"],
    ["192.168.1.1", "https://192.168.1.1/"],
    ["https://localhost:8443", "https://localhost:8443/"],
    ["例子.中国/路径", "https://xn--fsqu00a.xn--fiqs8s/%E8%B7%AF%E5%BE%84"],
    ["http://intranet/a", "http://intranet/a"],
  ])
    assert.equal(typedWebAddress(typed), address, typed);
  for (const typed of [
    "",
    "   ",
    "weather today",
    "weather",
    "3.14",
    "file:///C:/a.html",
    "C:\\a.html",
    "/a/b",
    "javascript:alert(1)",
    "data:text/html,x",
    "mailto:a@example.com",
    "metawork://settings",
    "user@example.com",
    "https://user:secret@example.com",
    "https://example.com\\@evil.example",
    "example.com:99999",
    "https://",
    `https://example.com/${"a".repeat(4096)}`,
  ])
    assert.equal(typedWebAddress(typed), null, typed);
});

test("only an absolute web link of the conversation opens beside it", () => {
  assert.equal(
    webPageAddress("https://example.com/a b"),
    "https://example.com/a%20b",
  );
  for (const href of [
    "docs/help",
    "#part",
    "//example.com",
    "https:example.com",
    "mailto:a@example.com",
    "https://user@example.com",
  ])
    assert.equal(webPageAddress(href), null, href);
});

const still = {
  rect: { left: 700.2, top: 90, right: 1100, bottom: 700 },
  resizing: false,
  moving: false,
  overlapped: false,
  inert: false,
  scale: 1.5,
};

test("one rule decides where a page stands and when it makes way", () => {
  const shown = webPageStage(still, false);
  assert.equal(shown.covered, false);
  // Whole device pixels: 700.2 CSS pixels are 1050.3 of them.
  assert.equal(shown.bounds.x, 700);
  assert.equal(shown.bounds.width, 400);
  assert.equal(shown.bounds.scale, 1.5);
  for (const cover of ["resizing", "moving", "overlapped", "inert"])
    assert.equal(
      webPageStage({ ...still, [cover]: true }, false).covered,
      true,
      cover,
    );
  // The page follows the window's own edge instead of blinking.
  assert.equal(webPageStage({ ...still, moving: true }, true).covered, false);
  assert.equal(
    webPageStage({ ...still, overlapped: true }, true).covered,
    true,
  );
  assert.equal(webPageStage({ ...still, rect: null }, false), null);
});

const bounds = { x: 700, y: 90, width: 400, height: 600, scale: 1 };
const visible = { bounds, covered: false };
const covered = { bounds, covered: true };

/** A Host that records each request and answers when told to. */
function fakeHost(answers = {}) {
  const sent = [];
  const waiting = [];
  const request =
    (name) =>
    (...args) => {
      sent.push([name, ...args]);
      const answer = answers[name] ?? "accepted";
      if (answer !== "wait") return Promise.resolve(answer);
      return new Promise((resolve) => waiting.push(resolve));
    };
  return {
    sent,
    waiting,
    answers,
    take() {
      return sent.splice(0);
    },
    host: {
      open: request("open"),
      openFile: request("openFile"),
      place: request("place"),
      act: request("act"),
      close: request("close"),
    },
  };
}
const settle = () => new Promise((resolve) => setImmediate(resolve));
const state = (pageId, value = {}) => ({
  generation: "1",
  pageId,
  kind: "state",
  state: {
    address: "https://example.com/",
    file: null,
    incomplete: false,
    title: "",
    loading: false,
    canGoBack: false,
    canGoForward: false,
    problem: null,
    ...value,
  },
});

test("a page opens once its tab has room and shows only while nothing covers it", async () => {
  const fake = fakeHost();
  const pages = new WebPages(fake.host);
  const id = pages.create("https://example.com/");
  await settle();
  assert.deepEqual(fake.take(), []);
  pages.show(id, covered);
  await settle();
  assert.deepEqual(fake.take(), [["open", id, "https://example.com/", bounds]]);
  pages.show(id, visible);
  await settle();
  pages.show(id, visible);
  await settle();
  assert.deepEqual(fake.take(), [["place", id, bounds]]);
  pages.show(id, covered);
  pages.show(id, visible);
  pages.hide(id);
  await settle();
  assert.deepEqual(fake.take(), [
    ["place", id, null],
    ["place", id, bounds],
    ["place", id, null],
  ]);
  pages.retain(new Set());
  await settle();
  assert.deepEqual(fake.take(), [["close", id]]);
  assert.deepEqual(pages.get(), {});
});

test("a page that moves sends its latest place, and hiding never waits", async () => {
  const fake = fakeHost();
  const pages = new WebPages(fake.host);
  const id = pages.create("https://example.com/");
  pages.show(id, covered);
  await settle();
  fake.take();
  fake.answers.place = "wait";
  const at = (x) => ({ bounds: { ...bounds, x }, covered: false });
  pages.show(id, at(1));
  pages.show(id, at(2));
  pages.show(id, at(3));
  assert.deepEqual(fake.take(), [["place", id, { ...bounds, x: 1 }]]);
  fake.waiting.shift()("accepted");
  await settle();
  assert.deepEqual(fake.take(), [["place", id, { ...bounds, x: 3 }]]);
  pages.show(id, covered);
  assert.deepEqual(fake.take(), [["place", id, null]]);
});

test("the address asked for shows while it loads, and the Host's from then on", async () => {
  const fake = fakeHost({ open: "wait" });
  const pages = new WebPages(fake.host);
  const id = pages.create(null);
  pages.show(id, visible);
  assert.deepEqual(fake.take(), []);
  pages.navigate(id, "https://a.example/");
  pages.navigate(id, "https://b.example/");
  assert.equal(fake.take().length, 1);
  pages.receive(state(id, { address: "https://a.example/", loading: true }));
  assert.equal(pages.get()[id].address, "https://b.example/");
  assert.equal(pages.get()[id].loading, true);
  fake.waiting.shift()("accepted");
  await settle();
  assert.deepEqual(fake.take()[0], ["open", id, "https://b.example/", bounds]);
  fake.waiting.shift()("accepted");
  await settle();
  pages.receive(
    state(id, { address: "https://c.example/login", title: "Bank" }),
  );
  assert.equal(pages.get()[id].address, "https://c.example/login");
  // Asking for another shows it at once. An event sent before the Host took
  // the request does not bring the page before back.
  pages.navigate(id, "https://d.example/");
  assert.equal(pages.get()[id].address, "https://d.example/");
  pages.receive(state(id, { address: "https://c.example/login" }));
  assert.equal(pages.get()[id].address, "https://d.example/");
  pages.receive(state(id, { address: "https://d.example/", loading: true }));
  fake.waiting.shift()("accepted");
  await settle();
  assert.equal(pages.get()[id].address, "https://d.example/");
  // The user stopped it: the page before is the one shown.
  pages.receive(state(id, { address: "https://c.example/login" }));
  assert.equal(pages.get()[id].address, "https://c.example/login");
  pages.receive(state(id, { address: null }));
  assert.equal(pages.get()[id].address, null);
  // Another connection's or an unknown page changes nothing.
  pages.receive(state("99", { title: "x" }));
  assert.equal(pages.get()["99"], undefined);
});

test("a released page loads again when its tab is shown", async () => {
  const fake = fakeHost();
  const pages = new WebPages(fake.host);
  const id = pages.create("https://example.com/");
  pages.show(id, visible);
  await settle();
  pages.receive(state(id, { address: "https://example.com/now" }));
  pages.hide(id);
  pages.receive({ generation: "1", pageId: id, kind: "released" });
  await settle();
  fake.take();
  pages.show(id, visible);
  await settle();
  assert.deepEqual(fake.take(), [
    ["open", id, "https://example.com/now", bounds],
    ["place", id, bounds],
  ]);
  // The Host may have released it before the event arrived.
  fake.answers.act = "missing";
  pages.act(id, "back");
  await settle();
  assert.deepEqual(
    fake.take().map(([name]) => name),
    ["act", "open", "place"],
  );
});

test("an address the Host cannot open leaves no page behind and can be tried again", async () => {
  const fake = fakeHost();
  const pages = new WebPages(fake.host);
  const id = pages.create("https://example.com/");
  pages.show(id, visible);
  await settle();
  fake.take();
  fake.answers.open = "unavailable";
  pages.navigate(id, "https://b.example/");
  await settle();
  assert.deepEqual(
    fake.take().map(([name]) => name),
    ["open", "close"],
  );
  assert.equal(pages.get()[id].problem, "unavailable");
  assert.equal(pages.get()[id].address, "https://b.example/");
  fake.answers.open = "accepted";
  pages.act(id, "reload");
  await settle();
  assert.deepEqual(
    fake.take().map(([name]) => name),
    ["open", "place"],
  );
  assert.equal(pages.get()[id].problem, null);
  // One that failed at an address the Host will not try again says so.
  pages.receive(state(id, { problem: "network" }));
  fake.answers.act = "rejected";
  pages.act(id, "reload");
  await settle();
  assert.equal(pages.get()[id].problem, "unavailable");
});

const report = {
  kind: "workspace",
  taskId: "3",
  workspaceId: "1",
  workspaceEpoch: "1",
  path: "site/report.html",
};
const onFile = (pageId, file, value) =>
  state(pageId, { address: null, file, ...value });

test("only an HTML file is a web page, and only a PDF is shown like one", () => {
  for (const path of ["a.html", "成果/季报.HTM", "a.b.html"])
    assert.ok(isHtmlFile(path), path);
  for (const path of ["a.xhtml", "html", "a.html.txt", "a.md", "a.svg"])
    assert.ok(!isHtmlFile(path), path);
  for (const path of ["a.pdf", "成果/合同.v2.PDF"])
    assert.ok(isPdfFile(path) && !isHtmlFile(path), path);
  for (const path of ["a.pdf.html", "pdf", "a.pdf.txt", "a.docx"])
    assert.ok(!isPdfFile(path), path);
});

test("a file opens in its tab's page by its identity, and shows as the Host says", async () => {
  const fake = fakeHost({ openFile: "opened" });
  const pages = new WebPages(fake.host);
  assert.equal(pages.pageOf("tab"), undefined);
  pages.openFile("tab", report, report.path);
  const id = pages.pageOf("tab");
  assert.equal(pages.get()[id].file, report.path);
  pages.show(id, visible);
  await settle();
  assert.deepEqual(fake.take(), [
    ["openFile", id, report, bounds],
    ["place", id, bounds],
  ]);
  pages.receive(onFile(id, "site/other.html"));
  assert.equal(pages.get()[id].file, "site/other.html");
  assert.equal(pages.get()[id].address, null);
  // It left for the web: the address alone is what it shows.
  pages.receive(state(id, { address: "https://example.com/" }));
  assert.equal(pages.get()[id].file, null);
  assert.equal(pages.get()[id].address, "https://example.com/");
  // Opened again, it comes back to the file, in the same page.
  pages.openFile("tab", report, report.path);
  assert.equal(pages.get()[id].file, report.path);
  assert.equal(pages.get()[id].address, null);
  await settle();
  assert.deepEqual(fake.take(), [["openFile", id, report, bounds]]);
  assert.equal(pages.pageOf("tab"), id);
  pages.close(id);
  assert.equal(pages.pageOf("tab"), undefined);
});

test("a file the Host does not show says why, and is asked for again", async () => {
  const fake = fakeHost();
  const pages = new WebPages(fake.host);
  pages.openFile("tab", report, report.path);
  const id = pages.pageOf("tab");
  pages.show(id, visible);
  for (const [answer, problem] of [
    ["missing", "missing"],
    ["restricted", "restricted"],
    ["stale_security", "restricted"],
    ["busy", "busy"],
    ["changed", "changed"],
    ["open_failed", "unavailable"],
    ["cancelled", "unavailable"],
  ]) {
    fake.answers.openFile = answer;
    pages.act(id, "reload");
    await settle();
    assert.equal(pages.get()[id].problem, problem, answer);
    assert.equal(pages.get()[id].file, report.path);
  }
  fake.answers.openFile = "opened";
  pages.act(id, "reload");
  await settle();
  assert.equal(pages.get()[id].problem, null);
  // What it was told of the file's page before goes with it.
  pages.receive(onFile(id, "site/report.html", { incomplete: true }));
  assert.equal(pages.get()[id].incomplete, true);
  // The Host gave the page up. What a page shows next is judged anew: a file
  // that may no longer be read is refused, and none stays on show.
  fake.take();
  fake.answers.openFile = "restricted";
  pages.receive(onFile(id, "site/other.html"));
  pages.receive({ generation: "1", pageId: id, kind: "released" });
  await settle();
  assert.deepEqual(
    fake.take().map(([name, , target]) => [name, target]),
    [["openFile", report]],
  );
  assert.equal(pages.get()[id].problem, "restricted");
  assert.equal(pages.get()[id].incomplete, false);
});

test("a page asks for a window on a file by its path", () => {
  const pages = new WebPages(fakeHost().host);
  const asked = [];
  pages.onFileWindow = (...args) => asked.push(args);
  const id = pages.create(null);
  const event = {
    generation: "1",
    pageId: id,
    kind: "file_window",
    file: "site/b.html",
  };
  assert.deepEqual(decodeWebPageEvent(event), event);
  pages.receive(event);
  assert.deepEqual(asked, [[id, "site/b.html"]]);
});

test("a refused download is said until the page loads again; a new connection forgets every page", async () => {
  const fake = fakeHost();
  const pages = new WebPages(fake.host);
  const opened = [];
  pages.onNewWindow = (...args) => opened.push(args);
  const id = pages.create("https://example.com/");
  pages.show(id, visible);
  await settle();
  const event = { generation: "1", pageId: id };
  pages.receive({ ...event, kind: "download_refused" });
  assert.equal(pages.get()[id].downloadRefused, true);
  pages.receive(state(id, { title: "Still here" }));
  assert.equal(pages.get()[id].downloadRefused, true);
  pages.receive(state(id, { loading: true }));
  assert.equal(pages.get()[id].downloadRefused, false);
  pages.receive({
    ...event,
    kind: "new_window",
    address: "https://b.example/",
  });
  assert.deepEqual(opened, [[id, "https://b.example/"]]);
  fake.take();
  pages.reset();
  pages.retain(new Set());
  await settle();
  assert.deepEqual(fake.take(), []);
});

test("web page events are read strictly", () => {
  assert.deepEqual(
    decodeWebPageEvent({
      generation: "1",
      pageId: "2",
      kind: "state",
      address: null,
      file: "site/季报.html",
      incomplete: true,
      title: "",
      loading: true,
      canGoBack: false,
      canGoForward: true,
      problem: "ended",
    }),
    {
      generation: "1",
      pageId: "2",
      kind: "state",
      state: {
        address: null,
        file: "site/季报.html",
        incomplete: true,
        title: "",
        loading: true,
        canGoBack: false,
        canGoForward: true,
        problem: "ended",
      },
    },
  );
  for (const value of [
    { generation: "1", pageId: "2", kind: "released", view: "main" },
    { generation: "1", pageId: "0", kind: "released" },
    { generation: "1", pageId: "2", kind: "closed" },
    { generation: "1", pageId: "2", kind: "new_window" },
    { generation: "1", pageId: "2", kind: "file_window", address: "x" },
  ])
    assert.throws(() => decodeWebPageEvent(value));
});

/** Just enough of a document for the watcher: boxes, layers and observers. */
function fakeDocument(ctx) {
  const box = (left, top, right, bottom) => ({
    left,
    top,
    right,
    bottom,
    width: right - left,
    height: bottom - top,
  });
  const node = (rect, { marks = [], children = [] } = {}) => ({
    children,
    contains: (other) => other === area,
    getBoundingClientRect: () => rect,
    matches: (selector) => marks.some((mark) => selector.includes(mark)),
  });
  const observers = [];
  class MutationObserver {
    constructor(callback) {
      observers.push(callback);
    }
    observe() {}
    disconnect() {}
  }
  const frames = [];
  const listeners = {};
  const target = {
    addEventListener: (name, listener) => (listeners[name] = listener),
    removeEventListener: (name) => delete listeners[name],
  };
  const area = {
    getBoundingClientRect: () => state.rect,
    closest: () => null,
  };
  const root = node(box(0, 0, 1280, 800));
  const state = {
    rect: box(700, 100, 1100, 700),
    animations: [],
    layers: [],
  };
  const real = {};
  const globals = {
    MutationObserver,
    ResizeObserver: undefined,
    window: {
      ...target,
      devicePixelRatio: 1,
      requestAnimationFrame: (run) => frames.push(run),
      cancelAnimationFrame: () => frames.splice(0),
    },
    document: {
      ...target,
      body: {
        get children() {
          return [root, ...state.layers];
        },
      },
      querySelector: () => null,
      querySelectorAll: () => [],
      getAnimations: () => state.animations,
    },
  };
  for (const [name, value] of Object.entries(globals)) {
    real[name] = globalThis[name];
    globalThis[name] = value;
  }
  ctx.after(() => Object.assign(globalThis, real));
  return {
    area,
    box,
    state,
    frames,
    /** A layer the interface puts over the window: its container is empty. */
    layer: (rect, marks) => ({
      ...node(box(0, 0, 0, 0), { children: [node(rect, { marks })] }),
      contains: () => false,
    }),
    changed: () => observers.forEach((callback) => callback([])),
    fire: (name, event) => listeners[name](event),
    /** Runs the frames asked for, and says how many there were. */
    settle() {
      let count = 0;
      while (frames.length && count < 20) {
        count++;
        frames.shift()();
      }
      return count;
    },
  };
}

test("only what lies over the page hides it: not a hint, nor a menu beside it", async (ctx) => {
  const { watchWebPageArea } =
    await import("../frontend/src/features/task-panel/web-page-area.ts");
  const page = fakeDocument(ctx);
  const told = [];
  const stop = watchWebPageArea(page.area, (stage) => told.push(stage));
  const last = () => told.at(-1).covered;
  assert.equal(last(), true, "not before it has stood still for a frame");
  assert.equal(page.settle(), 1);
  assert.equal(last(), false);
  assert.equal(
    page.frames.length,
    0,
    "nothing looks again until something changes",
  );

  const over = page.box(800, 200, 900, 300);
  const beside = page.box(100, 200, 300, 300);
  const everywhere = page.box(0, 0, 1280, 800);
  for (const [layer, covered] of [
    [page.layer(over), true],
    [page.layer(beside), false],
    [page.layer(over, ["[data-hover-hint]"]), false],
    [page.layer(everywhere, ['style*="inset: 0px"']), false],
  ]) {
    page.state.layers = [layer];
    page.changed();
    assert.equal(last(), covered);
    assert.equal(page.frames.length, 0);
    page.state.layers = [];
    page.changed();
    page.settle();
    assert.equal(last(), false);
  }

  // While the panel moves it waits for the end, not for the next frame.
  let finish;
  page.state.animations = [
    {
      playState: "running",
      finished: new Promise((resolve) => (finish = resolve)),
      effect: { target: { contains: () => true } },
    },
  ];
  page.fire("transitionrun", { propertyName: "color" });
  assert.equal(last(), false);
  page.fire("transitionrun", { propertyName: "flex-basis" });
  assert.equal(last(), true);
  assert.equal(page.frames.length, 0);
  page.state.animations = [];
  page.state.rect = page.box(600, 100, 1000, 700);
  finish();
  await settle();
  page.settle();
  assert.equal(last(), false);
  assert.equal(told.at(-1).bounds.x, 600);
  stop();
});
