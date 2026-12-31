import assert from "node:assert/strict";
import { join } from "node:path";
import test, { after, afterEach } from "node:test";
import { JSDOM } from "jsdom";
import { createElement, useRef } from "react";
import { createServer } from "vite";

import {
  quotesFromSelection,
  selectedQuoteText,
} from "../frontend/src/features/tasks/quote-selection.ts";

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
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  PointerEvent: dom.window.PointerEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
// jsdom lays nothing out: a selection is drawn over the first 100 pixels.
dom.window.Range.prototype.getClientRects = () => [
  { left: 0, top: 0, right: 100, bottom: 100 },
];

const { act, cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
after(() => vite.close());
afterEach(() => {
  cleanup();
  document.getSelection().removeAllRanges();
});
const { Markdown } = await vite.ssrLoadModule(
  "/src/components/ai/Markdown.tsx",
);
const { Conversation } = await vite.ssrLoadModule(
  "/src/components/ai/Conversation.tsx",
);
const { DraftQuoteCard, MessageQuotes } = await vite.ssrLoadModule(
  "/src/components/QuoteCard.tsx",
);
const { useSelectionQuoteMenu } = await vite.ssrLoadModule(
  "/src/features/tasks/SelectionQuoteMenu.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
const i18n = {
  locale: "en-US",
  t: (id, values) => translate("en-US", id, values),
};
const withI18n = (...children) =>
  createElement(I18nContext.Provider, { value: i18n }, ...children);

function selectAll(element) {
  const range = document.createRange();
  range.selectNodeContents(element);
  return range;
}
function textNode(root, text) {
  const walker = document.createTreeWalker(root, 4);
  while (walker.nextNode())
    if (walker.currentNode.data.includes(text)) return walker.currentNode;
  throw new Error(`no text ${text}`);
}
function between(root, from, to) {
  const range = document.createRange();
  const start = textNode(root, from);
  const end = textNode(root, to);
  range.setStart(start, start.data.indexOf(from));
  range.setEnd(end, end.data.indexOf(to) + to.length);
  return range;
}
function markdown(source) {
  const { container } = render(
    withI18n(
      createElement(Markdown, { "data-quote-source": "assistant" }, source),
    ),
  );
  return container.querySelector("[data-quote-source]");
}

test("a selected reply is quoted as the text it shows, with what a copy would lose", () => {
  const reply = markdown(
    [
      "First **bold** and",
      "`x = 1`.",
      "",
      "3. three",
      "4. four",
      "   - inner",
      "",
      "```js",
      "if (a) {",
      "  b();",
      "}",
      "```",
      "",
      "$$x^2$$",
      "",
      "- [x] done",
      "",
      "| Name | Value |",
      "| --- | --- |",
      "| a | 1 |",
    ].join("\n"),
  );
  assert.equal(
    selectedQuoteText(selectAll(reply), reply),
    [
      "First bold and x = 1.",
      "",
      "3. three",
      "4. four",
      "  - inner",
      "",
      "if (a) {",
      "  b();",
      "}",
      "",
      "$$x^2$$",
      "",
      "- [x] done",
      "",
      "Name\tValue",
      "a\t1",
    ].join("\n"),
  );
});

test("only the selected part is quoted, and a number only with the start of its item", () => {
  const reply = markdown("1. change the port\n2. restart the service\n\nDone.");
  const cut = (from, to) => selectedQuoteText(between(reply, from, to), reply);
  assert.equal(cut("the port", "restart"), "the port\n2. restart");
  assert.equal(cut("restart", "service"), "2. restart the service");
  assert.equal(cut("the port", "the port"), "the port");
  // A triple click ends the range at the start of the next block.
  const range = between(reply, "change", "port");
  range.setEnd(textNode(reply, "restart"), 0);
  assert.equal(selectedQuoteText(range, reply), "1. change the port");
});

test("a selection over several messages makes one quote for each, and none of the steps between", () => {
  document.body.innerHTML = `<div id="c">
    <section data-run-id="1"><p data-quote-source="user" data-quote-verbatim="">do  it
now</p><div data-quote-source="assistant"><p>one</p></div>
    <pre>TOOL OUTPUT</pre><div data-quote-source="assistant"><p>two</p></div></section>
    <section data-run-id="2"><p data-quote-source="user" data-quote-verbatim="">a</p><p data-quote-source="user" data-quote-verbatim="">b</p>
    <div data-quote-source="assistant"><p>three</p></div></section></div>`;
  const conversation = document.getElementById("c");
  assert.deepEqual(quotesFromSelection(selectAll(conversation), conversation), [
    { source: "user", text: "do  it\nnow" },
    { source: "assistant", text: "one\n\ntwo" },
    { source: "user", text: "a" },
    { source: "user", text: "b" },
    { source: "assistant", text: "three" },
  ]);
  assert.deepEqual(
    quotesFromSelection(between(conversation, "TOOL", "OUTPUT"), conversation),
    [],
  );
  document.body.innerHTML = "";
});

function Harness({ available = true, onAdd, onOwnMenu }) {
  const viewport = useRef(null);
  const menu = useSelectionQuoteMenu({
    viewport,
    available,
    onAddQuotes: onAdd,
  });
  return createElement(
    "div",
    null,
    createElement(
      Conversation,
      {
        viewportRef: viewport,
        onViewportMouseDownCapture: menu.onMouseDownCapture,
        onViewportContextMenu: menu.onContextMenu,
      },
      createElement(
        "div",
        { "data-quote-source": "assistant", tabIndex: -1 },
        createElement("p", null, "selected words"),
        createElement("a", { href: "https://example.com" }, "a link"),
      ),
      createElement("p", { "data-testid": "tool" }, "tool output"),
      createElement(
        "button",
        {
          type: "button",
          onContextMenu: (event) => {
            event.preventDefault();
            event.stopPropagation();
            onOwnMenu?.();
          },
        },
        "file.txt",
      ),
    ),
    menu.element,
  );
}
function choose(text) {
  const node = textNode(document.body, text);
  const selection = document.getSelection();
  selection.removeAllRanges();
  const range = selectAll(node);
  selection.addRange(range);
  return node.parentElement;
}
async function rightClick(element, at = { clientX: 10, clientY: 10 }) {
  await act(async () => {
    fireEvent.mouseDown(element, { button: 2, ...at });
    fireEvent.contextMenu(element, { button: 2, ...at });
  });
}
const menuOpen = () => screen.queryByRole("menu") !== null;

test("the menu opens on the selection the button went down on, and nowhere else", async () => {
  const added = [];
  render(withI18n(createElement(Harness, { onAdd: (q) => added.push(q) })));
  const words = textNode(document.body, "selected").parentElement;
  await rightClick(words);
  assert.ok(!menuOpen(), "no selection, no menu");

  choose("selected words");
  await rightClick(words, { clientX: 300, clientY: 300 });
  assert.ok(!menuOpen(), "a press beside the selection opens nothing");

  // macOS selects the word under the pointer between the two events.
  document.getSelection().removeAllRanges();
  fireEvent.mouseDown(words, { button: 2, clientX: 10, clientY: 10 });
  choose("selected words");
  await act(async () =>
    fireEvent.contextMenu(words, { button: 2, clientX: 10, clientY: 10 }),
  );
  assert.ok(!menuOpen(), "a selection the press made opens nothing");

  choose("selected words");
  await rightClick(words);
  assert.ok(menuOpen(), "the menu opens on the selection");
  await act(async () =>
    fireEvent.click(screen.getByRole("menuitem", { name: "Add to chat" })),
  );
  assert.deepEqual(added, [[{ source: "assistant", text: "selected words" }]]);
});

test("closing the menu gives the focus back to the conversation, not to a link in it", async () => {
  render(withI18n(createElement(Harness, { onAdd() {} })));
  // Where a press on the text leaves the focus.
  textNode(document.body, "selected").parentElement.parentElement.focus();
  await rightClick(choose("selected words"));
  assert.ok(menuOpen(), "the menu opens on the selection");
  await act(async () =>
    fireEvent.keyDown(document.activeElement, { key: "Escape" }),
  );
  await waitFor(() => assert.ok(!menuOpen(), "the menu is still open"));
  assert.equal(
    document.activeElement.className.includes("ai-conversation-viewport"),
    true,
  );
});

// WebKit leaves nothing selected as the menu takes the focus; jsdom leaves a
// caret and Chromium the selection.
function clearSelectionOnFocus(t) {
  const { focus } = dom.window.HTMLElement.prototype;
  t.mock.method(dom.window.HTMLElement.prototype, "focus", function (options) {
    focus.call(this, options);
    document.getSelection().removeAllRanges();
  });
}
const selected = () => document.getSelection().toString();

test("Escape leaves the text selected, and the menu opens on it again", async (t) => {
  clearSelectionOnFocus(t);
  render(withI18n(createElement(Harness, { onAdd() {} })));
  const words = choose("selected words");
  await rightClick(words);
  // The menu takes the focus a moment after it opens.
  await waitFor(() =>
    assert.equal(selected(), "", "the open menu has the focus"),
  );
  await act(async () =>
    fireEvent.keyDown(document.activeElement, { key: "Escape" }),
  );
  await waitFor(() => assert.equal(selected(), "selected words"));
  assert.ok(!menuOpen(), "the menu is still open");
  await rightClick(words);
  assert.ok(menuOpen(), "the menu opens on the selection it gave back");
});

test("a press outside only closes the menu, and leaves the text selected", async (t) => {
  clearSelectionOnFocus(t);
  render(withI18n(createElement(Harness, { onAdd() {} })));
  await rightClick(choose("selected words"));
  // The menu takes the focus a moment after it opens.
  await waitFor(() =>
    assert.equal(selected(), "", "the open menu has the focus"),
  );
  await act(async () => {
    fireEvent.pointerDown(document.body);
    fireEvent.mouseDown(document.body);
    fireEvent.click(document.body);
  });
  await waitFor(() => assert.equal(selected(), "selected words"));
  assert.ok(!menuOpen(), "the menu is still open");
});

test("nothing is selected again after an add or a new render of the text", async (t) => {
  clearSelectionOnFocus(t);
  const closings = {
    add: () =>
      fireEvent.click(screen.getByRole("menuitem", { name: "Add to chat" })),
    rendered: () => {
      textNode(document.body, "selected").replaceData(0, 8, "other");
      fireEvent.keyDown(document.activeElement, { key: "Escape" });
    },
  };
  for (const [name, close] of Object.entries(closings)) {
    render(withI18n(createElement(Harness, { onAdd() {} })));
    await rightClick(choose("selected words"));
    assert.ok(menuOpen(), `${name}: the menu opens`);
    await act(async () => close());
    await waitFor(() => assert.ok(!menuOpen(), `${name}: still open`));
    await act(() => new Promise((resolve) => setTimeout(resolve, 100)));
    assert.equal(selected(), "", name);
    cleanup();
  }
});

test("a file link keeps its own menu, and text that is not quoted can only be copied", async () => {
  let own = 0;
  render(
    withI18n(createElement(Harness, { onAdd() {}, onOwnMenu: () => own++ })),
  );
  choose("file.txt");
  await rightClick(screen.getByRole("button", { name: "file.txt" }));
  assert.equal(own, 1);
  assert.ok(!menuOpen(), "the link's own menu is the only one");

  choose("tool output");
  await rightClick(screen.getByTestId("tool"));
  const item = (name) => screen.getByRole("menuitem", { name });
  assert.equal(item("Add to chat").getAttribute("aria-disabled"), "true");
  assert.notEqual(item("Copy").getAttribute("aria-disabled"), "true");
});

test("a Task that takes no input offers only the copy", async () => {
  render(withI18n(createElement(Harness, { available: false, onAdd() {} })));
  await rightClick(choose("selected words"));
  assert.equal(
    screen
      .getByRole("menuitem", { name: "Add to chat" })
      .getAttribute("aria-disabled"),
    "true",
  );
});

test("Shift+F10 and the menu key open it from anywhere but a field", async () => {
  render(
    withI18n(
      createElement(Harness, { onAdd() {} }),
      createElement("textarea", { key: "field", "aria-label": "Message" }),
    ),
  );
  await act(async () =>
    fireEvent.keyDown(document.body, { key: "F10", shiftKey: true }),
  );
  assert.ok(!menuOpen(), "no selection, no menu");
  choose("selected words");
  await act(async () =>
    fireEvent.keyDown(screen.getByLabelText("Message"), {
      key: "ContextMenu",
    }),
  );
  assert.ok(!menuOpen(), "a field keeps the key");
  await act(async () =>
    fireEvent.keyDown(document.body, { key: "ContextMenu" }),
  );
  assert.ok(menuOpen(), "the key opens the menu");
});

test("a card says it is a quote and whose words it holds, and opens only when cut", async () => {
  const removed = [];
  const quote = { source: "user", text: "keep port 3000" };
  const { rerender } = render(
    withI18n(
      createElement(DraftQuoteCard, {
        quote,
        onRemove: () => removed.push(quote),
      }),
    ),
  );
  assert.match(
    screen.getByRole("listitem").textContent,
    /^Quote, From your message ?keep port 3000/,
  );
  fireEvent.click(screen.getByRole("button", { name: "Remove quote" }));
  assert.equal(removed.length, 1);

  rerender(withI18n(createElement(MessageQuotes, { quotes: undefined })));
  assert.equal(document.querySelectorAll('[role="list"]').length, 0);
  rerender(withI18n(createElement(MessageQuotes, { quotes: [quote] })));
  assert.equal(screen.queryAllByRole("button").length, 0);
  assert.equal(
    document
      .querySelector("[data-quote-card]")
      .getAttribute("data-quote-source"),
    "user",
  );
  // jsdom lays nothing out: a text taller than its two lines is said to be.
  const height = Object.getOwnPropertyDescriptor(
    dom.window.Element.prototype,
    "scrollHeight",
  );
  Object.defineProperty(dom.window.Element.prototype, "scrollHeight", {
    configurable: true,
    get: () => 90,
  });
  try {
    rerender(
      withI18n(
        createElement(MessageQuotes, {
          quotes: [{ source: "assistant", text: "1\n2\n3\n4" }],
        }),
      ),
    );
    const toggle = screen.getByRole("button", { name: "Show more" });
    assert.equal(toggle.getAttribute("aria-expanded"), "false");
    fireEvent.click(toggle);
    assert.equal(
      screen
        .getByRole("button", { name: "Show less" })
        .getAttribute("aria-expanded"),
      "true",
    );
  } finally {
    Object.defineProperty(dom.window.Element.prototype, "scrollHeight", height);
  }
});
