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
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;

Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  NodeFilter: dom.window.NodeFilter,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

if (!HTMLElement.prototype.hasPointerCapture)
  HTMLElement.prototype.hasPointerCapture = () => false;
if (!HTMLElement.prototype.setPointerCapture)
  HTMLElement.prototype.setPointerCapture = () => undefined;
if (!HTMLElement.prototype.releasePointerCapture)
  HTMLElement.prototype.releasePointerCapture = () => undefined;

const { cleanup, render, screen, fireEvent, within } =
  await import("./renderer-testing-library.mjs");
globalThis.ResizeObserver = class {
  observe() {}
  disconnect() {}
};
dom.window.matchMedia = (media) => ({
  media,
  matches: false,
  addEventListener() {},
  removeEventListener() {},
});
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => {};

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const { KnowledgePage } = await vite.ssrLoadModule(
  "/src/features/knowledge/KnowledgePage.tsx",
);
function renderKnowledge(props) {
  return render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(KnowledgePage, props),
    ),
  );
}
const readingSpace = {
  id: "reading",
  name: "Reference",
  description: "",
  owner: "Me",
  shared: false,
  files: [
    {
      name: "folder/Source.md",
      size: "2 KB",
      body: "Source material",
      status: "ready",
    },
  ],
  pages: [
    {
      title: "Overview",
      body: "Verified finding",
      references: ["folder/Source.md"],
      topic: "Research",
    },
  ],
};

test("Knowledge service absence stays distinct from an empty catalog and the guide cannot enable creation", () => {
  renderKnowledge({});
  assert.ok(screen.getByText(/Knowledge spaces are currently unavailable/));
  assert.ok(
    screen
      .getAllByRole("button", { name: "New knowledge space" })
      .every((b) => b.disabled),
  );
  assert.equal(screen.getAllByText("—").length, 3);
  assert.equal(screen.queryByText(/0 knowledge spaces/), null);
  fireEvent.click(
    screen.getByRole("button", { name: /Using knowledge spaces/ }),
  );
  assert.ok(screen.getByRole("heading", { name: "Using knowledge spaces" }));
  assert.equal(
    screen.queryByRole("button", { name: "New knowledge space" }),
    null,
  );
  fireEvent.click(
    screen.getByRole("button", { name: /Back to knowledge spaces/i }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Shared with me" }));
  assert.ok(
    screen
      .getAllByRole("button", { name: /Add shared/ })
      .every((b) => b.disabled),
  );
});

test("Knowledge read-only catalog distinguishes missing permissions from unavailable data", () => {
  renderKnowledge({ spaces: [] });
  assert.equal(screen.queryByText(/currently unavailable/), null);
  assert.ok(screen.getByText("0 knowledge spaces"));
  fireEvent.click(
    screen.getByRole("button", { name: /Using knowledge spaces/ }),
  );
  assert.equal(screen.queryByText(/currently unavailable/), null);
  assert.equal(
    screen.queryByRole("button", { name: "New knowledge space" }),
    null,
  );
});

test("Read-only spaces preserve categorization, collapse and access boundaries", () => {
  renderKnowledge({
    spaces: [
      readingSpace,
      {
        ...readingSpace,
        id: "s",
        name: "Shared",
        shared: true,
        owner: "Team",
        members: [{ name: "Private", at: "", type: "" }],
      },
    ],
  });
  const nav = within(
    screen.getByRole("navigation", { name: "Knowledge navigation" }),
  );
  assert.ok(screen.getByRole("button", { name: "Open Reference" }));
  fireEvent.click(nav.getByRole("button", { name: /Shared with me/ }));
  assert.equal(screen.queryByRole("button", { name: "Open Reference" }), null);
  fireEvent.click(
    screen.getByRole("button", { name: "Collapse knowledge sidebar" }),
  );
  fireEvent.click(
    screen.getByRole("button", { name: "Expand knowledge sidebar" }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Open Shared" }));
  assert.equal(
    screen.getByRole("button", { name: "Add to chat" }).disabled,
    true,
  );
  assert.equal(screen.queryByRole("button", { name: "Add materials" }), null);
  fireEvent.click(screen.getByRole("tab", { name: "Sharing & links" }));
  fireEvent.click(screen.getByRole("button", { name: "Insights" }));
  assert.equal(screen.queryByText("Private"), null);
  assert.ok(screen.getByText("Only the owner can view this"));
});

test("Knowledge graph and sharing use supplied facts and support keyboard navigation", () => {
  renderKnowledge({
    spaces: [
      {
        ...readingSpace,
        points: [{ term: "Clarity", pages: ["Overview"] }],
        shareEnabled: true,
      },
    ],
  });
  fireEvent.click(screen.getByRole("button", { name: "Open Reference" }));
  assert.equal(screen.getAllByRole("tab").length, 4);
  fireEvent.click(screen.getByRole("tab", { name: "Graph" }));
  fireEvent.doubleClick(screen.getByRole("button", { name: "Clarity" }));
  assert.ok(screen.getByText("Verified finding"));
  fireEvent.keyDown(screen.getByRole("tab", { name: "Graph" }), {
    key: "ArrowRight",
  });
  assert.equal(
    screen
      .getByRole("tab", { name: "Sharing & links" })
      .getAttribute("aria-selected"),
    "true",
  );
  const sharing = screen.getByRole("switch", {
    name: "Knowledge space sharing",
  });
  assert.equal(sharing.checked, true);
  assert.equal(sharing.disabled, true);
  assert.ok(
    screen.getAllByRole("button", { name: "Copy" }).every((b) => b.disabled),
  );
  fireEvent.click(screen.getByRole("button", { name: "Insights" }));
  assert.equal(screen.getAllByText("—").length, 4);
});

test("Knowledge file and Wiki readers preserve source jumps and collapsible reading panes", () => {
  renderKnowledge({ spaces: [readingSpace] });
  fireEvent.click(screen.getByRole("button", { name: "Open Reference" }));
  fireEvent.click(
    screen.getByRole("button", { name: "View file folder/Source.md" }),
  );
  assert.ok(screen.getByText("Source material"));
  fireEvent.click(screen.getByRole("button", { name: "Overview" }));
  assert.equal(
    screen.getByRole("tab", { name: "Wiki" }).getAttribute("aria-selected"),
    "true",
  );
  assert.ok(screen.getByText("Verified finding"));
  fireEvent.click(screen.getByRole("button", { name: "Collapse details" }));
  assert.equal(screen.queryByText("Verified finding"), null);
  fireEvent.click(screen.getByRole("button", { name: "Expand: Overview" }));
  fireEvent.click(screen.getByRole("button", { name: /\[1\] Source.md/ }));
  assert.equal(
    screen.getByRole("tab", { name: "Files" }).getAttribute("aria-selected"),
    "true",
  );
  assert.ok(screen.getByText("Source material"));
});

test("Knowledge materials validate links and emit a selection without simulating an upload", () => {
  const submissions = [];
  renderKnowledge({
    spaces: [readingSpace],
    actions: {
      addMaterials: (...args) => submissions.push(args),
      organize: true,
    },
  });
  fireEvent.click(screen.getByRole("button", { name: "Open Reference" }));
  fireEvent.click(screen.getByRole("button", { name: "Add materials" }));
  const dialog = within(screen.getByRole("dialog"));
  fireEvent.click(dialog.getByRole("tab", { name: "Web links" }));
  const field = dialog.getByRole("textbox", { name: "Web links" });
  const add = dialog.getByRole("button", { name: "Add links" });
  fireEvent.change(field, { target: { value: "javascript:alert(1)" } });
  fireEvent.click(add);
  assert.ok(dialog.getByRole("alert"));
  const url = "https://example.invalid/reference";
  fireEvent.change(field, { target: { value: url } });
  fireEvent.click(add);
  assert.equal(submissions.length, 0);
  fireEvent.click(dialog.getByRole("button", { name: "Close" }));
  assert.equal(submissions.length, 0);
  fireEvent.click(screen.getByRole("button", { name: "Add materials" }));
  const next = within(screen.getByRole("dialog"));
  fireEvent.click(next.getByRole("tab", { name: "Web links" }));
  fireEvent.change(next.getByRole("textbox", { name: "Web links" }), {
    target: { value: url },
  });
  fireEvent.click(next.getByRole("button", { name: "Add links" }));
  fireEvent.click(next.getByRole("button", { name: "Organize materials" }));
  assert.deepEqual(submissions, [
    [
      "reading",
      { items: [{ name: url, url }], organizer: "general", organize: true },
    ],
  ]);
  assert.equal(screen.queryByText(url), null);
});
