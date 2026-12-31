// The preview of Office documents: the module that drives the component, and
// the view around it. The component is a stand-in that records what it is
// asked; that the real one draws in both WebViews is checked by hand
// (docs/validation.md).
import assert from "node:assert/strict";
import { join } from "node:path";
import test, { after, afterEach, beforeEach } from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useState } from "react";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
dom.window.document.fonts = { load: async () => [] };

const { act, cleanup, fireEvent, render } =
  await import("./renderer-testing-library.mjs");

const component = "@silurus/ooxml/";
const standIn = "\0office-stand-in/";
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
  // Resolved here, or Node would load the package itself.
  ssr: { noExternal: [/^@silurus\/ooxml/] },
  plugins: [
    {
      name: "office-stand-in",
      enforce: "pre",
      resolveId: (id) =>
        id.startsWith(component)
          ? standIn + id.slice(component.length)
          : undefined,
      load: (id) =>
        id.startsWith(standIn)
          ? `const kind = ${JSON.stringify(id.slice(standIn.length))};
class Engine { static load(data, options) { return globalThis.office.load(kind, data, options); } }
class Viewer { static open(host, engine, options) { return globalThis.office.view(host, engine, options); } }
export class DocxDocument extends Engine {}
export class PptxPresentation extends Engine {}
export class XlsxWorkbook extends Engine {}
export class DocxScrollViewer { static fromDocument = Viewer.open; }
export class PptxScrollViewer { static fromPresentation = Viewer.open; }
export class XlsxViewer { static fromWorkbook = Viewer.open; }
export const chartEx = "chart-ex of " + kind;
export const tiff = { render: (...given) => globalThis.office.decode(...given) };
export const isTiffDecodeError = (error) => error.code === "ooxml-tiff-decode";`
          : undefined,
    },
  ],
});
after(() => vite.close());
const { openOfficeDocument } = await vite.ssrLoadModule(
  "/src/features/task-panel/office-document.ts",
);
const { FilePreviewView } = await vite.ssrLoadModule(
  "/src/features/task-panel/FilePreviewView.tsx",
);
const { useFilePreviewTabs } = await vite.ssrLoadModule(
  "/src/features/task-panel/useFilePreviewTabs.ts",
);
const { I18nProvider } = await vite.ssrLoadModule("/src/i18n/provider.tsx");
const { FileMenuScope, FileMenuProvider } = await vite.ssrLoadModule(
  "/src/components/FileMenu.tsx",
);

// Loaded ahead, so that what a test waits for is the document alone.
for (const kind of ["docx", "xlsx", "pptx", "chart-ex", "tiff"])
  await vite.ssrLoadModule(component + kind);
const nextTurn = () => new Promise((resolve) => setImmediate(resolve));
/**
 * Waits until the component was given the document and no sheet is on its way,
 * however long that takes here. What follows from either runs before the next
 * turn of the event loop. The limit only ends a wait for what never comes.
 */
async function settle() {
  const limit = performance.now() + 30_000;
  do {
    assert.ok(performance.now() < limit, "the document or a sheet never came");
    await nextTurn();
  } while (!office.given || office.coming > 0);
}
const failure = (code) => Object.assign(Error(code), { code });

/** What stands for the component, and what it was asked. */
class Office {
  log = [];
  sheets = [{ name: "One", rows: [] }];
  pages = 10;
  page = 0;
  sheet = 0;
  offset = { x: 0, y: 0 };
  scale = 1;
  layout = Promise.resolve();
  loading = null;
  /** Whether it was given the document opened last, shown or not. */
  given = false;
  /** How many sheets asked for are neither there nor given up. */
  coming = 0;
  /** Whether its place can be read only while it is in the page. */
  inPage = false;
  refusal = null;
  async load(kind, data, options) {
    this.kind = kind;
    this.loadOptions = options;
    this.bytes = data.byteLength;
    this.given = true;
    if (this.loading) await this.loading;
    if (this.refusal) throw this.refusal;
    const office = this;
    return {
      destroy: () => office.log.push("engine destroyed"),
      waitUntilLayoutComplete: () => office.layout,
      getBookmarkPage: (name) => ({ there: 6 })[name],
      getWorksheet: async (index) => ({ rows: office.sheets[index].rows }),
      isHidden: (index) => office.sheets[index].hidden === true,
    };
  }
  view(host, _engine, options) {
    this.host = host;
    this.options = options;
    const office = this;
    office.log.push("viewer opened");
    // A sheet, the first one too, comes a while after it is asked for, at its
    // top, and only the last one asked for does. Before it nothing scrolls. It
    // goes by its name before it is told.
    let asked = 0;
    let arrived = false;
    const bringSheet = async (index) => {
      const request = ++asked;
      await nextTurn();
      if (request !== asked) return;
      if (office.sheets[index].error) throw office.sheets[index].error;
      arrived = true;
      office.sheet = index;
      office.offset = { x: 0, y: 0 };
      await nextTurn();
      if (request !== asked) return;
      options.onSheetChange(index, office.sheets.length);
    };
    const showSheet = (index) => {
      office.coming++;
      return bringSheet(index).finally(() => office.coming--);
    };
    const viewer = {
      destroy: () => office.log.push("viewer destroyed"),
      get pageCount() {
        return office.pages;
      },
      get slideCount() {
        return office.pages;
      },
      get topVisiblePage() {
        return office.inPage && !host.isConnected ? 0 : office.page;
      },
      get topVisibleSlide() {
        return office.page;
      },
      scrollToPage: (page) => (office.page = page),
      scrollToSlide: (page) => (office.page = page),
      get sheetIndex() {
        return office.sheet;
      },
      get sheetCount() {
        return office.sheets.length;
      },
      get sheetNames() {
        return office.sheets.map(({ name }) => name);
      },
      goToSheet: showSheet,
      getScale: () => office.scale,
      getViewportOffset: () => office.offset,
      setViewportOffset: async (offset) => {
        if (arrived) office.offset = offset;
      },
      scrollToCell: async (cell) => office.log.push(`cell ${cell}`),
    };
    if (this.kind === "xlsx") {
      office.sheets.forEach(({ name }, index) => {
        const tab = document.createElement("button");
        tab.textContent = name;
        tab.addEventListener("click", () =>
          viewer.goToSheet(index).catch(options.onError),
        );
        host.append(tab);
      });
      void showSheet(0);
    }
    return viewer;
  }
}
let office;
beforeEach(() => {
  office = globalThis.office = new Office();
});
afterEach(() => cleanup());

function open(format, position = null) {
  const events = [];
  office.given = false;
  const opened = openOfficeDocument(
    document.createElement("div"),
    { format, bytes: new Blob(["PK"]) },
    position,
    { damagedPart: "broken" },
    {
      onShown: () => events.push("shown"),
      onNotices: (notices) => events.push(notices),
      onFailure: (reason) => events.push({ failure: reason }),
      onWebLink: (address) => events.push({ link: address }),
    },
  );
  return { events, opened };
}

test("a document is shown from its bytes, and lets go of everything with its place", async () => {
  for (const format of ["docx", "pptx"]) {
    office = globalThis.office = new Office();
    const { events, opened } = open(format);
    await settle();
    assert.deepEqual([office.kind, office.bytes], [format, 2]);
    assert.deepEqual(events, ["shown"]);
    office.page = 4;
    assert.deepEqual(opened.close(), { page: 4 });
    assert.deepEqual(office.log, [
      "viewer opened",
      "viewer destroyed",
      "engine destroyed",
    ]);
    // Ended once, it has no place left and nothing more to end.
    assert.equal(opened.close(), null);
    assert.equal(office.log.length, 3);
  }
});

test("a document let go while it loads is never drawn", async () => {
  for (const format of ["docx", "xlsx", "pptx"]) {
    office = globalThis.office = new Office();
    let loaded;
    office.loading = new Promise((resolve) => (loaded = resolve));
    const { events, opened } = open(format);
    await settle();
    assert.equal(opened.close(), null);
    loaded();
    await settle();
    assert.deepEqual(office.log, ["engine destroyed"]);
    assert.deepEqual(events, []);
  }
});

test("the reader comes back to the place the document still has", async () => {
  for (const [format, position, expected] of [
    ["docx", { page: 3 }, { page: 3 }],
    ["docx", { page: 30 }, { page: 9 }],
    ["pptx", { page: 30 }, { page: 9 }],
    // A place in a file that was another format is none of this one's.
    ["pptx", { sheet: 1, x: 0, y: 9 }, { page: 0 }],
  ]) {
    office = globalThis.office = new Office();
    const { opened } = open(format, position);
    await settle();
    assert.deepEqual(opened.close(), expected);
  }
  // The pages of a long document are laid out one after another: the reader
  // is back once theirs is, and stays where they went meanwhile.
  for (const { ready, moved, before, expected } of [
    { ready: 9, moved: 0, before: 8, expected: 8 },
    { ready: 8, moved: 0, before: 0, expected: 8 },
    { ready: 9, moved: 2, before: 2, expected: 2 },
    // It has become shorter than their page, which only its end tells.
    { ready: 6, moved: 0, before: 0, expected: 5 },
  ]) {
    office = globalThis.office = new Office();
    let laidOut;
    office.layout = new Promise((resolve) => (laidOut = resolve));
    office.pages = 2;
    const { events, opened } = open("docx", { page: 8 });
    await settle();
    assert.deepEqual([events, office.page], [["shown"], 0]);
    office.page = moved;
    office.pages = ready;
    office.options.onVisiblePageChange(moved, ready, false);
    await settle();
    assert.equal(office.page, before);
    if (ready === 8) office.pages = 10;
    laidOut();
    await settle();
    assert.deepEqual(opened.close(), { page: expected });
  }
  // Left before it was there, the place is still the one to come back to.
  office = globalThis.office = new Office();
  office.layout = new Promise(() => {});
  office.pages = 2;
  const { opened: left } = open("docx", { page: 8 });
  await settle();
  assert.deepEqual(left.close(), { page: 8 });
  const sheets = [
    { name: "One", rows: [] },
    { name: "Two", rows: [] },
    { name: "Away", rows: [], hidden: true },
  ];
  for (const [position, expected] of [
    // The one it opens with, too, which is not there yet when it opens.
    ["One", ["One", 700]],
    ["Two", ["Two", 300]],
    ["Gone", ["One", 700]],
    ["Away", ["One", 700]],
  ]) {
    office = globalThis.office = new Office();
    office.sheets = sheets;
    open("xlsx", {
      sheet: position,
      offsets: new Map([
        ["One", { x: 5, y: 700 }],
        ["Two", { x: 5, y: 300 }],
      ]),
    });
    await settle();
    assert.deepEqual([sheets[office.sheet].name, office.offset.y], expected);
  }
});

test("every sheet comes back to its own place", async () => {
  office.sheets = ["One", "Two", "Lost"].map((name) => ({ name, rows: [] }));
  office.sheets[2].error = failure(undefined);
  const { opened } = open("xlsx");
  await settle();
  const press = (name) =>
    [...office.host.querySelectorAll("button")]
      .find(({ textContent }) => textContent === name)
      .click();
  const at = () => [office.sheets[office.sheet].name, office.offset];
  office.offset = { x: 40, y: 700 };
  press("Two");
  await settle();
  assert.deepEqual(at(), ["Two", { x: 0, y: 0 }]);
  office.offset = { x: 0, y: 300 };
  // The tab of the sheet shown, too, shows it from its top. Pressed again or
  // left while it is there, it keeps the place it had.
  for (const name of ["Two", "One"]) {
    press("Two");
    await nextTurn();
    assert.equal(office.offset.y, 0);
    press(name);
    await settle();
  }
  assert.deepEqual(at(), ["One", { x: 40, y: 700 }]);
  // The zoom is that of every sheet.
  office.scale = 2;
  press("Two");
  await settle();
  assert.deepEqual(at(), ["Two", { x: 0, y: 600 }]);
  // A link of the sheet, and another sheet asked for before it is there.
  office.log.length = 0;
  office.options.onHyperlinkClick({ kind: "internal", ref: "One!A9" });
  press("Two");
  await settle();
  assert.deepEqual([at(), office.log], [["Two", { x: 0, y: 600 }], []]);
  // One that does not come leaves the sheet shown, where the reader goes on.
  press("Lost");
  await settle();
  office.offset = { x: 0, y: 800 };
  assert.deepEqual(opened.close(), {
    sheet: "Two",
    offsets: new Map([
      ["One", { x: 20, y: 350 }],
      ["Two", { x: 0, y: 400 }],
    ]),
  });
});

test("a document that cannot be shown says why, once", async () => {
  for (const [code, reason] of [
    ["encrypted", "encrypted"],
    ["unsupported-encryption", "encrypted"],
    ["ooxml-resource-limit", "too_large"],
    ["not-ooxml", "damaged"],
    ["legacy-binary-format", "damaged"],
    [undefined, "damaged"],
  ]) {
    office = globalThis.office = new Office();
    office.refusal = failure(code);
    const { events, opened } = open("docx");
    await settle();
    assert.deepEqual(events, [{ failure: reason }]);
    assert.equal(opened.close(), null);
  }
});

// Without them the component leaves the place blank or in English, and tells no
// one: neither shows in a notice.
test("the newer charts and TIFF pictures are drawn in every format", async () => {
  for (const format of ["docx", "xlsx", "pptx"]) {
    office = globalThis.office = new Office();
    open(format);
    await settle();
    const { chartEx, tiff } = office.loadOptions;
    assert.equal(chartEx, "chart-ex of chart-ex");
    office.decode = async (...given) => given;
    assert.deepEqual(await tiff.render("bytes", "size"), ["bytes", "size"]);
  }
});

test("a TIFF picture that cannot be decoded is left out, and its page is not", async (t) => {
  t.after(() => {
    delete globalThis.ImageData;
    delete globalThis.createImageBitmap;
  });
  globalThis.ImageData = class {
    constructor(...size) {
      this.size = size;
    }
  };
  globalThis.createImageBitmap = async ({ size }) => ({ blank: size });
  const { events } = open("docx");
  await settle();
  const { tiff } = office.loadOptions;
  office.decode = async () => {
    throw failure("ooxml-tiff-decode");
  };
  assert.deepEqual(await tiff.render("bytes"), { blank: [1, 1] });
  assert.deepEqual(events, ["shown", ["pictures"]]);
  // Any other failure is the component's own to answer.
  office.decode = async () => {
    throw failure("ooxml-resource-limit");
  };
  await assert.rejects(tiff.render("bytes"), { code: "ooxml-resource-limit" });
});

test("one sheet past the limits ends the whole workbook, which could show no other", async () => {
  office.sheets = [
    { name: "One", rows: [] },
    { name: "Huge", rows: [], error: failure("ooxml-resource-limit") },
  ];
  const { events } = open("xlsx");
  await settle();
  assert.deepEqual(events, ["shown"]);
  // What pressing its tab does.
  office.options.onError(failure("ooxml-resource-limit"));
  office.options.onError(failure("ooxml-resource-limit"));
  assert.deepEqual(events, ["shown", { failure: "too_large" }]);
  assert.deepEqual(office.log, [
    "viewer opened",
    "viewer destroyed",
    "engine destroyed",
  ]);
  assert.ok(office.loadOptions.xlsxWorksheetLimits.maxCells >= 1_000_000);
  assert.equal(office.loadOptions.xlsxWorksheetLimits.maxRows, 1_048_576);
});

test("what is missing from a document is said while it is", async () => {
  const cell = (formula, value) => ({ formula, value });
  office.sheets = [
    {
      name: "One",
      rows: [
        {
          cells: [
            cell("SUM(A1:A9)", { type: "empty" }),
            cell('_xlfn.DISPIMG("ID_1",1)', { type: "text", text: "=DISP…" }),
          ],
        },
      ],
    },
    {
      name: "Two",
      rows: [
        {
          cells: [
            cell("A1", { type: "number", number: 0 }),
            // A formula may well answer with no text.
            cell('IF(A1,"","")', { type: "text", text: "" }),
            { value: { type: "empty" } },
          ],
        },
      ],
    },
  ];
  const { events } = open("xlsx");
  await settle();
  assert.deepEqual(events.at(-1), ["formulas", "cell_pictures"]);
  // Said of the sheet shown, and of no other.
  office.options.onSheetChange(1, 2);
  await settle();
  assert.deepEqual(events.at(-1), []);
  office.options.onPartFailure({});
  office.options.onSheetChange(0, 2);
  await settle();
  assert.deepEqual(events.at(-1), [
    "damaged_part",
    "formulas",
    "cell_pictures",
  ]);
  for (const format of ["docx", "xlsx", "pptx"]) {
    office = globalThis.office = new Office();
    const { events: said } = open(format);
    await settle();
    said.length = 0;
    await office.loadOptions.math.loadMathJax();
    office.options.onError(failure(undefined));
    assert.deepEqual(said, [["equations"], ["equations", "damaged_part"]]);
  }
});

test("a document's own links move within it, and only web addresses leave it", async () => {
  const press = (target) => office.options.onHyperlinkClick(target);
  for (const format of ["docx", "xlsx", "pptx"]) {
    office = globalThis.office = new Office();
    const { events } = open(format);
    await settle();
    events.length = 0;
    for (const url of [
      "https://example.com/a?b=1",
      "javascript:alert(1)",
      "mailto:a@example.com",
      "tel:1",
      "file:///C:/a.txt",
      "https://user:pass@example.com/",
      "other.docx",
    ])
      press({ kind: "external", url });
    assert.deepEqual(events, [{ link: "https://example.com/a?b=1" }]);
  }
  press({ kind: "internal", ref: "slide", slideIndex: 7 });
  assert.equal(office.page, 7);

  office = globalThis.office = new Office();
  open("docx");
  await settle();
  press({ kind: "internal", ref: "there" });
  press({ kind: "internal", ref: "nowhere" });
  await settle();
  assert.equal(office.page, 6);

  office = globalThis.office = new Office();
  office.sheets = ["One", "It's here", "Away"].map((name) => ({
    name,
    rows: [],
    hidden: name === "Away",
  }));
  open("xlsx");
  await settle();
  office.log.length = 0;
  for (const ref of [
    "$C$3",
    "'It''s here'!B200:C300",
    "Gone!A1",
    "Away!A1",
    "a name",
  ]) {
    press({ kind: "internal", ref });
    await settle();
  }
  assert.deepEqual(office.log, ["cell C3", "cell B200"]);
  assert.equal(office.sheet, 1);
});

test("hidden sheets and comments stay out, and hidden slides are dimmed", async () => {
  open("xlsx");
  await settle();
  const { hiddenSheetMode, comments, errorPlaceholder } = office.options;
  assert.deepEqual([hiddenSheetMode, comments], ["skip", false]);
  assert.equal(errorPlaceholder.title, "broken");
  open("pptx");
  await settle();
  assert.equal(office.options.hiddenSlideMode, "dim");
});

function held(version, format = "docx") {
  let valid = true;
  const listeners = new Set();
  const end = () => {
    valid = false;
    for (const listener of listeners) listener();
  };
  return {
    format,
    version,
    get bytes() {
      return valid ? new Blob(["PK"]) : null;
    },
    valid: () => valid,
    subscribe: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    end,
  };
}

const empty = { content: "", truncated: false, redacted: false };
const file = {
  displayPath: "docs/report.docx",
  target: {
    kind: "workspace",
    taskId: "1",
    workspaceId: "1",
    workspaceEpoch: "1",
    path: "docs/report.docx",
  },
};
function viewOf(preview, props = {}) {
  return createElement(
    I18nProvider,
    null,
    createElement(
      FileMenuProvider,
      { value: { perform: async () => null, connected: true } },
      createElement(
        FileMenuScope,
        null,
        createElement(FilePreviewView, {
          state: {
            selected: {
              id: "a",
              title: "report.docx",
              displayPath: file.displayPath,
            },
            phase: "settled",
            preview,
          },
          file,
          mode: "preview",
          scrollTop: 0,
          documentPosition: { current: null },
          onModeChange: () => {},
          onScrollTopChange: () => {},
          onRetry: () => {},
          webLink: { failedLabel: "", onOpen: async () => true },
          onOpenInBrowser: async () => true,
          ...props,
        }),
      ),
    ),
  );
}
const ready = (document) => ({ ...empty, state: "ready", document });
const said = (container) =>
  [...container.querySelectorAll(".task-panel-resource-flags span")].map(
    (element) => element.textContent,
  );

test("the preview keeps the reader's place from one content to the next", async () => {
  const position = { current: { page: 5 } };
  office.inPage = true;
  const { container, rerender, unmount } = render(
    viewOf(ready(held("1")), { documentPosition: position }),
  );
  const busy = () =>
    container
      .querySelector(".task-panel-office-document")
      ?.getAttribute("aria-busy");
  assert.equal(busy(), "true");
  await act(settle);
  assert.equal(busy(), "false");
  assert.equal(office.page, 5);
  office.page = 6;
  office.log.length = 0;
  office.given = false;
  rerender(viewOf(ready(held("2")), { documentPosition: position }));
  // The last is let go before the next has the same room.
  await act(settle);
  assert.deepEqual(office.log, [
    "viewer destroyed",
    "engine destroyed",
    "viewer opened",
  ]);
  assert.equal(office.page, 6);
  unmount();
  assert.deepEqual(position.current, { page: 6 });
});

test("the preview says what is missing and what it could not open", async () => {
  const pressed = [];
  let opens = false;
  const { container } = render(
    viewOf(ready(held("1")), {
      onOpenInBrowser: async (address) => {
        pressed.push(address);
        return opens;
      },
    }),
  );
  await act(settle);
  assert.deepEqual(said(container), []);
  await act(async () => office.options.onPartFailure({}));
  const [missing] = said(container);
  assert.match(missing, /damaged/u);
  const press = () =>
    act(async () => {
      office.options.onHyperlinkClick({
        kind: "external",
        url: "https://example.com/",
      });
      await settle();
    });
  await press();
  assert.equal(said(container).length, 2);
  opens = true;
  await press();
  assert.deepEqual(said(container), [missing]);
  assert.deepEqual(pressed, ["https://example.com/", "https://example.com/"]);
});

test("a document that is not shown keeps its name, the reason and what else to do with it", async () => {
  const card = (container) => {
    const details = container.querySelector(".task-panel-file-details");
    return (
      details && [
        details.querySelector("strong").textContent,
        details.querySelector("p").textContent,
        details.querySelector("button")?.getAttribute("aria-haspopup"),
      ]
    );
  };
  office.refusal = failure("encrypted");
  const locked = render(viewOf(ready(held("1"))));
  await act(settle);
  assert.deepEqual(card(locked.container), [
    "report.docx",
    "This file has a password and cannot be previewed in the app.",
    "menu",
  ]);
  locked.unmount();
  // The Host's own limit reads the same as the component's.
  const large = render(
    viewOf({ ...empty, state: "unsupported", reason: "document_limit" }),
  );
  assert.deepEqual(card(large.container), [
    "report.docx",
    "This file is too large to preview in the app.",
    "menu",
  ]);
});

test("a document whose authority ended is taken off, to be read again", async () => {
  let retried = 0;
  const content = held("1");
  const { container } = render(
    viewOf(ready(content), { onRetry: () => retried++ }),
  );
  await act(settle);
  await act(async () => content.end());
  assert.deepEqual(office.log.slice(1), [
    "viewer destroyed",
    "engine destroyed",
  ]);
  assert.equal(
    container.querySelector(".task-panel-office-document") === null,
    true,
  );
  fireEvent.click(container.querySelector("button"));
  assert.equal(retried, 1);
});

test("reading a file again keeps a document that is the same, and shows one that changed", async () => {
  const answers = [];
  const released = [];
  let tabs;
  const tab = {
    kind: "workspace",
    taskId: "1",
    tabId: "tab",
    title: "report.docx",
    displayPath: file.displayPath,
    workspaceId: "1",
    workspaceEpoch: "1",
    path: file.displayPath,
  };
  const load = async () => {
    const version = answers.shift();
    const document = held(version.split(" ")[0]);
    return {
      ...ready(document),
      release: () => {
        released.push(version);
        document.end();
      },
    };
  };
  const ids = new Set(["tab"]);
  function Tabs() {
    const [, redraw] = useState(0);
    tabs = useFilePreviewTabs("1", ids, load);
    tabs.redraw = redraw;
    return null;
  }
  render(createElement(Tabs));
  const read = async (version) => {
    answers.push(version);
    await act(async () => {
      tabs.open(tab);
      await nextTurn();
    });
    return tabs.resources.tab.preview.document;
  };
  const first = await read("1");
  assert.equal((await read("1 again")) === first, true);
  assert.deepEqual(released, ["1 again"]);
  const second = await read("2");
  assert.deepEqual(
    [second === first, second.version, first.valid()],
    [false, "2", false],
  );
  assert.deepEqual(released, ["1 again", "1"]);
});
