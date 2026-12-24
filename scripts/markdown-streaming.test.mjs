import assert from "node:assert/strict";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createElement, StrictMode } from "react";
import { unified } from "unified";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><body></body>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
});
const { cleanup, render } = await import("./renderer-testing-library.mjs");
const vite = await createServer({
  root: "frontend",
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { Markdown } = await vite.ssrLoadModule(
  "/src/components/ai/Markdown.tsx",
);
test.afterEach(cleanup);
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function markdown(text, streaming, strict = false) {
  const element = createElement(
    Markdown,
    { streaming, interactive: false },
    text,
  );
  return strict ? createElement(StrictMode, null, element) : element;
}

// Ignore only the serializer's whitespace at the root. Everything inside a
// list, table, code block or formula (including whitespace) stays in the HTML.
function documentHtml(container) {
  const root = container.firstElementChild.cloneNode(true);
  for (const node of [...root.childNodes]) {
    if (node.nodeType === 3 && /^\s*$/.test(node.textContent)) node.remove();
  }
  return root.innerHTML;
}

const cases = {
  lists:
    "1. 一\n\n2. 二\n\n   continued\n\n   - nested\n   - item\n\n1) one\n2) two\n\n7. seven\n8. eight\n\n- tight\n- list",
  paragraphs: "Setext\n======\nparagraph\n| a | b |\n| - | - |\n| 1 | 2 |",
  continuation: "> quote\nlazy quote\n> tail\n\n- list\nlazy list\n  - inner",
  code: "paragraph\n\n    indented\n\n    continues\n\n   ```js\n   first\n\n     second\n   ```",
  math: "intro\n\n$$\nx^2\n+y\n$$\n\n```math\na+b\n```\n\n$$\nnot closed",
  gfm: "<section>\nhidden\n</section>\n\n- [x] ~~old~~\n- [ ] https://example.org/foo",
  chinese:
    "**https://example.com/a**，看**《说明》**再做。\n\n- [https://example.com/b，约3~5天\n- 原价~~“100”~~现价\n\n**注意：**$$x$$（www.example.com）。\n\n访问**https://example.com**即可，~~https://example.com/~用户~~已停用",
  definition: "[use][a]\n\nbody\n\n[a]: https://example.com",
  footnote: "see[^1]\n\nbody\n\n[^1]: note",
  nestedDefinitions:
    "[use][a] and [^b]\n\nbody\n\n> [a]: /url\n\n- [^b]: footnote",
  nestedFootnote: "[use][a] and [^b]\n\nbody\n\n> [^b]: note\n\n- [a]: /url",
  bom: "\ufeff# Heading\n\n$$\nx\n$$\n\nlast",
  embeddedBom: "intro\n\n\ufeff# Literal heading\n\nlast",
  crlf: "intro\r\n\r\n   ```\r\n   code\r\n   ```\r\nitem",
};
for (const [label, text] of Object.entries(cases)) {
  for (const step of [1, 7]) {
    test(`streaming ${label}, ${step}-character updates`, () => {
      const stream = render(markdown("", true, true));
      const whole = render(markdown("", false));
      const source = text + "\n\nnext\nline\n";
      for (let i = 0; i < source.length; i += step) {
        const prefix = source.slice(0, i + step);
        stream.rerender(markdown(prefix, true, true));
        whole.rerender(markdown(prefix, false));
        assert.equal(
          documentHtml(stream.container),
          documentHtml(whole.container),
          JSON.stringify(prefix),
        );
      }
    });
  }
}

// Observe actual inputs to react-markdown's unified parser, including any
// extra parses of already settled blocks, without substituting a renderer.
function observeParses(t) {
  const inputs = [];
  const processor = Object.getPrototypeOf(unified);
  const parse = processor.parse;
  t.mock.method(processor, "parse", function (file) {
    inputs.push(String(file));
    return parse.call(this, file);
  });
  return inputs;
}

test("a rewrite discards settled blocks and definitions use the whole prefix", (t) => {
  const inputs = observeParses(t);
  const stream = render(markdown("", true));
  const whole = render(markdown("", false));
  for (const text of [
    "first\n\nsecond\n\nthird\n",
    "first\n\nsecond\n\nthird\nbody",
    "changed\n\n[use][x]\n\nthird\n",
    "changed\n\n[use][x]\n\nthird\ntext",
    "changed\n\n[use][x]\n\nthird\ntext\n\n> [x]: /file",
    "changed\n\n[use][x]\n\nthird\ntext\n\n> [x]: /file2",
    "new stream\n\nmore",
  ]) {
    inputs.length = 0;
    stream.rerender(markdown(text, true));
    if (text.includes("]:") || text.startsWith("new stream"))
      assert.deepEqual(inputs, [text]);
    whole.rerender(markdown(text, false));
    assert.equal(documentHtml(stream.container), documentHtml(whole.container));
  }
});

const blocks = [
  "## Station summary\n\n",
  "The **weekday** readings follow. ".repeat(4) + "\n\n",
  "- Monday\n- Tuesday\n  - Midday\n\n",
  "```js\nconst site = 'east';\n\nread(site);\n```\n\n",
  "| site | MW |\n| --- | ---: |\n| east | 32 |\n\n",
];

test("parser work for a mixed reply grows with the streamed length", (t) => {
  const inputs = observeParses(t);
  const step = 16;
  const longestBlock = Math.max(...blocks.map((block) => block.length));
  const statistics = [];
  for (const length of [24 * 1024, 48 * 1024]) {
    const section = blocks.join("");
    const text = section
      .repeat(Math.ceil(length / section.length))
      .slice(0, length);
    const stream = render(markdown("", true));
    const whole = render(markdown("", false));
    let openStart = 0;
    let openSum = 0,
      fullSum = 0,
      maxOpen = 0,
      settledSum = 0;
    for (let end = step; end <= length; end += step) {
      const prefix = text.slice(0, end);
      inputs.length = 0;
      stream.rerender(markdown(prefix, true));
      const open = inputs.at(-1);
      assert.ok(open && prefix.endsWith(open));
      assert.equal(inputs.join(""), prefix.slice(openStart));
      openStart = end - open.length;
      openSum += open.length;
      maxOpen = Math.max(maxOpen, open.length);
      for (const settled of inputs.slice(0, -1)) settledSum += settled.length;
      fullSum += prefix.length;
      if (end % 2048 === 0 || end === length) {
        whole.rerender(markdown(prefix, false));
        assert.equal(
          documentHtml(stream.container),
          documentHtml(whole.container),
        );
      }
    }
    assert.ok(maxOpen <= 2 * longestBlock + step);
    // Settling a block costs at most one standalone render of those bytes.
    assert.equal(settledSum, openStart);
    statistics.push({ length, maxOpen, openSum, settledSum, fullSum });
    stream.unmount();
    whole.unmount();
  }
  t.diagnostic(JSON.stringify({ longestBlock, step, statistics }));
  const [short, long] = statistics;
  assert.ok(long.openSum <= 2.2 * short.openSum);
  assert.ok(long.fullSum >= 3.99 * short.fullSum);
});
