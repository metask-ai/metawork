import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
test.after(() => vite.close());

const { DelimitedTable, parseDelimitedTable } = await vite.ssrLoadModule(
  "/src/features/task-panel/DelimitedTable.tsx",
);

test("CSV preserves whitespace, quoted delimiters, line breaks and empty fields", () => {
  assert.deepEqual(
    parseDelimitedTable(
      "结果/内容.CsV",
      '\uFEFF"一,二",  003 ,,"四""五"\r\n,"a\r\nb"," c ",\r\n',
    ),
    [
      ["一,二", "  003 ", "", '四"五'],
      ["", "a\r\nb", " c ", ""],
    ],
  );
  assert.deepEqual(parseDelimitedTable("one.csv", '""\r\rthree'), [
    [""],
    [""],
    ["three"],
  ]);
});

test("TSV uses tabs only and preserves the last empty cell at EOF", () => {
  assert.deepEqual(
    parseDelimitedTable("data.TSV", 'a,b\t"x\ty"\n"one\ntwo"\t'),
    [
      ["a,b", "x\ty"],
      ["one\ntwo", ""],
    ],
  );
});

test("unsupported, empty and malformed input falls back to source", () => {
  assert.equal(parseDelimitedTable("data.csv.txt", "a,b"), null);
  for (const content of [
    "",
    "\uFEFF",
    "x,\0",
    'a,"b',
    'a,"b""',
    'a,b"c',
    '"a"b,c',
    "a,b\nc",
  ]) {
    assert.equal(parseDelimitedTable("data.csv", content), null, content);
  }
});

test("table budgets bound input size, rows, columns and total cell count", () => {
  for (const [withinLimit, extra] of [
    ["a".repeat(256 * 1024), "a"],
    ["x\n".repeat(1_500), "x"],
    [",".repeat(255), ","],
    ["a,b,c,d,e,f,g,h,i,j\n".repeat(1_000), "a,b,c,d,e,f,g,h,i,j"],
  ]) {
    assert.ok(parseDelimitedTable("data.csv", withinLimit));
    assert.equal(parseDelimitedTable("data.csv", withinLimit + extra), null);
  }
});

test("every row renders as plain data, including markup and formulas", () => {
  const rows = parseDelimitedTable(
    "data.csv",
    '<img src=x>,=1+2\n"https://example.org",<script>1</script>',
  );
  const fragment = JSDOM.fragment(
    renderToStaticMarkup(createElement(DelimitedTable, { rows })),
  );
  const table = fragment.firstElementChild;
  assert.ok(table.matches("table.task-panel-delimited-table"));
  assert.equal(table.querySelector("th, thead, td *"), null);
  assert.deepEqual(
    Array.from(table.rows, (row) =>
      Array.from(row.cells, (cell) => cell.textContent),
    ),
    rows,
  );
});
