import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import test from "node:test";
import { withToolSummary } from "./test-support/run-tools-fixture.mjs";

import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

const vite = await createServer({
  root: "frontend",
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { Markdown, renderMarkdownForClipboard } = await vite.ssrLoadModule(
  "/src/components/ai/Markdown.tsx",
);
const { runFileReferenceLinks } = await vite.ssrLoadModule(
  "/src/stores/run-file-references.ts",
);
const { resolveWorkspaceFileLink } = await vite.ssrLoadModule(
  "/src/stores/workspace-file-links.ts",
);

test.after(async () => {
  await vite.close();
});

// Interactive Markdown in the product always has the Host's link opener;
// without one a web link is plain text, and its href could not be checked.
const webLink = { failedLabel: "Could not open", onOpen: async () => true };

test("renders common Markdown and GFM without raw HTML", () => {
  const markup = renderToStaticMarkup(
    createElement(
      Markdown,
      null,
      "# Result\n\n- [x] done\n\n| key | value |\n| --- | --- |\n| a | b |\n\n<script>alert(1)</script>",
    ),
  );

  assert.match(markup, /<h1>Result<\/h1>/);
  assert.match(markup, /type="checkbox"/);
  assert.match(markup, /<table>/);
  assert.doesNotMatch(markup, /<script>/);
});

test("a checklist item does not take the class of a Task list row", () => {
  for (const props of [{}, { textResourcesOnly: true }]) {
    const markup = renderToStaticMarkup(
      createElement(Markdown, props, "- [x] done\n- [ ] open"),
    );
    assert.equal((markup.match(/type="checkbox"/g) ?? []).length, 2);
    assert.doesNotMatch(markup, /task-list-item/);
  }
});

test("<br> breaks the line, in a table cell too, and other tags are not shown", async () => {
  await rendersAs([
    ["一<br>二<BR />三", "一<br/>\n二<br/>\n三"],
    ["<b>粗</b><hr>一", "粗一"],
  ]);
  const table = "| a |\n| --- |\n| 一<br>二 |";
  for (const html of [
    shownHtml(table),
    await renderMarkdownForClipboard(table),
  ])
    assert.match(html, /<td>一<br\/>\n二<\/td>/);
});

test("a single newline starts a line only where asked for, and in what is copied", async () => {
  const source = "时间：周一\n地点：三楼  \n人员：全体";
  const lines = "<p>时间：周一<br/>\n地点：三楼<br/>\n人员：全体</p>";
  assert.equal(shownHtml(source, { typedLines: true }), lines);
  assert.equal(await renderMarkdownForClipboard(source), lines);
  assert.equal(
    shownHtml(source),
    "<p>时间：周一\n地点：三楼<br/>\n人员：全体</p>",
  );
});

test("drops unsafe link protocols and anchors, which nothing scrolls to", () => {
  const markup = renderToStaticMarkup(
    createElement(
      Markdown,
      { webLink },
      '[safe](/docs) [scheme-relative](//example.com) [unsafe](javascript:alert("x")) note[^1]\n\n[^1]: text',
    ),
  );

  assert.match(markup, /href="\/docs"/);
  assert.doesNotMatch(markup, /href="\/\//);
  assert.doesNotMatch(markup, /javascript:/);
  assert.doesNotMatch(markup, /href="#/);
});

test("clipboard Markdown is semantic, inert HTML without product UI", async () => {
  const markup = await renderMarkdownForClipboard(
    [
      "# 标题",
      "",
      "> 引用",
      "",
      "- [x] 完成",
      "  - 嵌套",
      "",
      "| key | value |",
      "| --- | --- |",
      "| a | b |",
      "",
      "[external](https://example.com) [mail](mailto:test@example.com)",
      "[relative](report.txt) [file](file:///tmp/report.txt)",
      "![diagram](https://example.com/diagram.png)",
      "",
      "`inline`",
      "",
      "```ts",
      "const answer = 42;",
      "```",
      "",
      "```",
      "second",
      "```",
      "",
      '<button aria-label="bad">bad</button><script>alert(1)</script>',
    ].join("\n"),
  );

  assert.match(markup, /<h1>标题<\/h1>/);
  assert.match(markup, /<blockquote>/);
  assert.match(markup, /<ul>\s*<li>\[x\] 完成/);
  assert.match(markup, /<table>/);
  assert.match(markup, /href="https:\/\/example.com"/);
  assert.match(markup, /href="mailto:test@example.com"/);
  assert.match(markup, /<span>relative<\/span>/);
  assert.match(markup, /<span>file<\/span>/);
  assert.match(markup, /<span>diagram<\/span>/);
  assert.equal((markup.match(/<pre>/g) ?? []).length, 2);
  assert.doesNotMatch(
    markup,
    /<(?:button|input|img|script)\b|class=|style=|javascript:|file:\/\//,
  );
});

// The document as it is shown, without the elements that only the app needs.
function shownHtml(source, props) {
  return renderToStaticMarkup(
    createElement(Markdown, { webLink, ...props }, source),
  )
    .replace(/^<div class="ai-markdown">|<\/div>$/g, "")
    .replace(/<span class="ai-markdown-web-link">(.*?<\/a>)<\/span>/g, "$1");
}

async function rendersAs(cases) {
  for (const [source, expected] of cases) {
    const html = `<p>${expected}</p>`;
    assert.equal(shownHtml(source), html, `shown: ${source}`);
    assert.equal(
      await renderMarkdownForClipboard(source),
      html,
      `copied: ${source}`,
    );
  }
}

const link = (url, text = url) =>
  `<a href="${encodeURI(url)}">${text}</a>`.replaceAll("&", "&amp;");

test("a bare URL ends at Chinese punctuation", async () => {
  const app = link("https://example.com/app");
  const a = link("https://example.com/a");
  const b = link("https://example.com/b");
  const www = link("http://www.example.com", "www.example.com");
  await rendersAs([
    ["https://example.com/app，然后登录。", `${app}，然后登录。`],
    [
      "**https://example.com/app**，然后登录。",
      `<strong>${app}</strong>，然后登录。`,
    ],
    ["https://example.com/app。", `${app}。`],
    ["https://example.com/app（登录页）。", `${app}（登录页）。`],
    ["（https://example.com/a）", `（${a}）`],
    ["www.example.com，然后", `${www}，然后`],
    ["https://example.com，然后", `${link("https://example.com")}，然后`],
    ["https://example.com/a(b)，c", `${link("https://example.com/a(b)")}，c`],
    ["https://example.com/a。https://example.com/b。", `${a}。${b}。`],
    [
      "https://example.com/a?b=1&c=2。",
      `${link("https://example.com/a?b=1&c=2")}。`,
    ],
    [
      "打开《https://example.com/a》和“https://example.com/b”…",
      `打开《${a}》和“${b}”…`,
    ],
    ["https://example.com/a.，b", `${a}.，b`],
    [
      "https://example.com/帮助/入门，继续",
      `${link("https://example.com/帮助/入门")}，继续`,
    ],
  ]);
});

test("a bare URL ends before emphasis that closes against Chinese text", async () => {
  const site = link("https://example.com");
  const app = link("https://example.com/app");
  const old = link("https://example.com/old");
  const www = link("http://www.example.com", "www.example.com");
  await rendersAs([
    ["访问**https://example.com**即可", `访问<strong>${site}</strong>即可`],
    [
      "**请打开https://example.com/app**然后登录",
      `<strong>请打开${app}</strong>然后登录`,
    ],
    ["~~https://example.com/old~~已停用", `<del>${old}</del>已停用`],
    ["*https://example.com*即可", `<em>${site}</em>即可`],
    [
      "***https://example.com/app***即可",
      `<em><strong>${app}</strong></em>即可`,
    ],
    ["访问**www.example.com**即可", `访问<strong>${www}</strong>即可`],
    ["**见https://example.com/app.**然后", `<strong>见${app}.</strong>然后`],
    // One `~` belongs to the URL, as do markers that ASCII text follows.
    ["https://example.com/~用户/主页", link("https://example.com/~用户/主页")],
    ["https://example.com/a*b~~c", link("https://example.com/a*b~~c")],
    ["**https://example.com**next", `**${link("https://example.com**next")}`],
  ]);
});

test("a bare URL keeps the dots and hyphens of an article address", async () => {
  const people = link("https://zh.wikipedia.org/wiki/列奥纳多·达·芬奇");
  const economy = link(
    "https://en.wikipedia.org/wiki/Cobb–Douglas_production_function",
  );
  await rendersAs([
    ["https://zh.wikipedia.org/wiki/列奥纳多·达·芬奇", people],
    ["[https://zh.wikipedia.org/wiki/列奥纳多·达·芬奇，b", `[${people}，b`],
    ["https://en.wikipedia.org/wiki/Cobb–Douglas_production_function", economy],
    [
      "https://example.com/a\u2010b\u2011c\u2012d",
      link("https://example.com/a\u2010b\u2011c\u2012d"),
    ],
    ["https://example.com/a——说明", `${link("https://example.com/a")}——说明`],
  ]);
});

test("a bare URL ends at full-width symbols, not at arrows or emoji", async () => {
  const a = link("https://example.com/a");
  await rendersAs([
    ["https://example.com｜说明", `${link("https://example.com")}｜说明`],
    ...[..."～｜＋＝＜＞"].map((symbol) => [
      `https://example.com/a${symbol}说明`,
      `${a}${symbol}说明`,
    ]),
    ["https://example.com/a→b", link("https://example.com/a→b")],
    ["https://example.com/🎉x", link("https://example.com/🎉x")],
  ]);
});

test("a bare URL that only GFM's second search finds ends there too", async () => {
  const a = link("https://example.com/a");
  const b = link("https://example.com/b");
  const www = link("http://www.example.com", "www.example.com");
  await rendersAs([
    ["[https://example.com/a，b", `[${a}，b`],
    ["[https://example.com/a，https://example.com/b，c", `[${a}，${b}，c`],
    ["[参考：https://example.com/a，b]", `[参考：${a}，b]`],
    ["（www.example.com）。", `（${www}）。`],
    ["[https://foo，b", "[https://foo，b"],
    ["[https://example.com/a**即可", `[${a}**即可`],
    ["[https://example.com/a~~已停用", `[${a}~~已停用`],
    ["[https://example.com/a**，b", `[${a}**，b`],
    ["[https://example.com/a｜b", `[${a}｜b`],
    ["[https://example.com/a\u3000b", `[${a}\u3000b`],
    [
      "[https://example.com/~用户，b",
      `[${link("https://example.com/~用户")}，b`,
    ],
    ["[访问**https://example.com/a**即可", `[访问<strong>${a}</strong>即可`],
  ]);
});

test("links that do not end at Chinese punctuation are unchanged", async () => {
  await rendersAs([
    ["https://example.com/帮助/入门", link("https://example.com/帮助/入门")],
    [
      "[帮助](https://example.com/帮助)",
      link("https://example.com/帮助", "帮助"),
    ],
    [
      "[帮助，中心](https://example.com/帮助，中心)",
      link("https://example.com/帮助，中心", "帮助，中心"),
    ],
    [
      "<https://example.com/帮助，入门>",
      link("https://example.com/帮助，入门"),
    ],
    ["https://例子.测试/路径", link("https://例子.测试/路径")],
    [
      "See https://example.com/a, then https://example.com/b.",
      `See ${link("https://example.com/a")}, then ${link("https://example.com/b")}.`,
    ],
    [
      "(see https://example.com/a(b))",
      `(see ${link("https://example.com/a(b)")})`,
    ],
    [
      "联系 a@example.com，谢谢",
      `联系 ${link("mailto:a@example.com", "a@example.com")}，谢谢`,
    ],
  ]);
});

test("emphasis next to Chinese text or punctuation is recognized", async () => {
  await rendersAs([
    ["**注意：**请保存", "<strong>注意：</strong>请保存"],
    ["看**《说明》**再做", "看<strong>《说明》</strong>再做"],
    ["**“重点”**内容", "<strong>“重点”</strong>内容"],
    ["共**100%**完成", "共<strong>100%</strong>完成"],
    ["用**`npm`**安装", "用<strong><code>npm</code></strong>安装"],
    ["**第一步。**打开", "<strong>第一步。</strong>打开"],
    ["***重要！***请看", "<em><strong>重要！</strong></em>请看"],
    ["点击**设置（右上角）**打开", "点击<strong>设置（右上角）</strong>打开"],
    ["*注意：*请保存", "<em>注意：</em>请保存"],
    ["**bold** and *it*.", "<strong>bold</strong> and <em>it</em>."],
    [
      "file_name_here 和中file_name_here文",
      "file_name_here 和中file_name_here文",
    ],
    ["`a，**b：**c`", "<code>a，**b：**c</code>"],
  ]);
});

test("strikethrough takes two tildes, next to Chinese punctuation as well", async () => {
  await rendersAs([
    ["~~旧价（含税）~~新价", "<del>旧价（含税）</del>新价"],
    ["原价~~“100”~~现价", "原价<del>“100”</del>现价"],
    ["~~旧~~新", "<del>旧</del>新"],
    ["约3~5天，共10~20个", "约3~5天，共10~20个"],
  ]);
});

// `npm run dev` serves the development build of the Markdown parser, which
// also asserts how its syntax extensions use it.
test("the Markdown rules hold in the parser's development build", () => {
  const script = `
    import { unified } from "unified";
    import remarkParse from "remark-parse";
    import { markdownSyntax } from "./frontend/src/components/ai/markdown-syntax.ts";
    const parser = unified().use(remarkParse).use(markdownSyntax);
    const source = "**https://example.com/app**，[www.example.com/a.，~~“b”~~c";
    process.stdout.write(JSON.stringify(parser.parse(source)));
  `;
  const { status, stdout, stderr } = spawnSync(
    process.execPath,
    ["--conditions=development", "--input-type=module", "--eval", script],
    { encoding: "utf8", timeout: 60_000 },
  );
  assert.equal(status, 0, stderr);
  assert.match(stdout, /"url":"https:\/\/example\.com\/app"/);
  assert.match(stdout, /"url":"http:\/\/www\.example\.com\/a"/);
});

function referenceMarkup(source, names = ["random_1.txt", "report a.txt"]) {
  return renderToStaticMarkup(
    createElement(
      Markdown,
      {
        webLink,
        references: new Map(
          names.map((name) => [
            name,
            { label: `Preview ${name}`, onOpen() {} },
          ]),
        ),
      },
      source,
    ),
  );
}

test("known references are inline actions in prose, inline code and Markdown links", () => {
  for (const source of [
    "已生成：random_1.txt。",
    "`random_1.txt` — 随机文件",
    "[打开文件](random_1.txt)",
    "[打开文件][ref]\n\n[ref]: random_1.txt",
    "[报告](report%20a.txt)",
  ]) {
    const markup = referenceMarkup(source);
    assert.equal((markup.match(/<button/g) ?? []).length, 1, source);
    assert.match(markup, /class="[^"]*ai-markdown-reference/);
    assert.doesNotMatch(markup, /<a\b/);
  }
  assert.match(referenceMarkup("`random_1.txt`"), /<code>random_1.txt<\/code>/);
});

test("reference matching respects text boundaries and does not alter code, images or external links", () => {
  const markup = referenceMarkup(
    [
      "random_1.txt.bak other/random_1.txt prefixrandom_1.txt random_1.txt@example.com",
      "`cat random_1.txt`",
      "```txt\nrandom_1.txt\n```",
      "```\nrandom_1.txt\n```",
      "    random_1.txt",
      "[random_1.txt](https://example.com/random_1.txt)",
      "[外部](//example.com/random_1.txt)",
      "![random_1.txt](https://example.com/image.png)",
      "[邮箱](mailto:test@example.com)",
      "[未知](missing.txt) [坏编码](%ZZ.txt)",
      "[危险](javascript:alert%281%29) [本地](file:///random_1.txt)",
    ].join("\n\n"),
  );
  assert.doesNotMatch(markup, /ai-markdown-reference/);
  assert.match(markup, /href="https:\/\/example.com\/random_1.txt"/);
  assert.match(markup, /href="mailto:test@example.com"/);
  assert.doesNotMatch(markup, /href="(?:missing|%ZZ)|javascript:|file:\/\//);
});

test("reference names are literal and longest matches win without changing surrounding text", () => {
  const markup = referenceMarkup("输出：(report[1].txt)、dir/report[1].txt。", [
    "report[1].txt",
    "dir/report[1].txt",
  ]);
  assert.equal((markup.match(/<button/g) ?? []).length, 2);
  assert.match(markup, /Preview dir\/report\[1\].txt/);
  assert.match(markup, /输出：\(/);
});

test("Run link aliases retain exact references and reject ambiguous basenames", () => {
  const old = { id: "old", displayPath: "a/index.html" };
  const latest = { id: "latest", displayPath: "a/index.html" };
  const other = { id: "other", displayPath: "b/index.html" };
  const run = {
    tools: [
      { order: "10", fileRefs: [latest] },
      { order: "2", fileRefs: [old] },
    ],
  };
  let links = runFileReferenceLinks(withToolSummary(run));
  assert.equal(links.get("index.html").id, "latest");
  assert.equal(links.get("a/index.html").id, "latest");
  assert.equal(links.get("./a/index.html").id, "latest");
  run.tools.push({ order: "11", fileRefs: [other] });
  links = runFileReferenceLinks(withToolSummary(run));
  assert.equal(links.has("index.html"), false);
  assert.equal(links.get("b/index.html").id, "other");
  assert.equal(links.get("a/index.html").id, "latest");
  assert.equal(runFileReferenceLinks(withToolSummary({ tools: [] })).size, 0);
  assert.equal(run.tools[0].fileRefs[0], latest);
  // A Windows display path gives its file name as an alias too.
  const windows = { id: "windows", displayPath: "src\\main.zig" };
  links = runFileReferenceLinks(
    withToolSummary({ tools: [{ order: "1", fileRefs: [windows] }] }),
  );
  assert.equal(links.get("main.zig").id, "windows");
  assert.equal(links.get("src\\main.zig").id, "windows");
});

function localLinkMarkup(source, resolve, names = ["random_1.txt"]) {
  const destinations = [];
  const markup = renderToStaticMarkup(
    createElement(
      Markdown,
      {
        webLink,
        references: new Map(
          names.map((name) => [
            name,
            { label: `Preview ${name}`, onOpen() {} },
          ]),
        ),
        localLinks(destination) {
          destinations.push(destination);
          return resolve(destination);
        },
      },
      source,
    ),
  );
  return { markup, destinations };
}

test("explicit local links without a Run reference are resolved by the feature", () => {
  const { markup, destinations } = localLinkMarkup(
    [
      "[已存在](p0-file-manifest.csv)",
      "[绝对路径](/Users/me/ws/out/report.txt)",
      "[尖括号](</Users/me/ws/my report.txt>)",
      "[文件 URL](file:///Users/me/ws/a%20b.txt)",
      "[驱动器](C:\\ws\\a.txt)",
      "[定义][manifest]",
      "",
      "[manifest]: out/manifest.csv",
    ].join("\n\n"),
    (destination) => ({ label: `Open ${destination}`, onOpen() {} }),
  );
  assert.deepEqual(destinations, [
    "p0-file-manifest.csv",
    "/Users/me/ws/out/report.txt",
    "/Users/me/ws/my report.txt",
    "file:///Users/me/ws/a%20b.txt",
    "C:\\ws\\a.txt",
    "out/manifest.csv",
  ]);
  assert.equal((markup.match(/<button/g) ?? []).length, 6);
  assert.match(markup, /aria-label="Open \/Users\/me\/ws\/my report.txt"/);
  assert.doesNotMatch(markup, /<a\b|href=/);
});

test("Run references keep precedence and other text never becomes a local link", () => {
  const { markup, destinations } = localLinkMarkup(
    [
      "[打开文件](random_1.txt) missing.txt `missing.txt`",
      "```\n[代码](missing.txt)\n```",
      "![图片](missing.png)",
      "[网页](https://example.com/a.txt) [邮箱](mailto:test@example.com)",
      "[锚点](#section) [查询](?q=1) [外部](//example.com/a.txt)",
    ].join("\n\n"),
    () => assert.fail("only explicit local destinations are resolved"),
  );
  assert.deepEqual(destinations, []);
  assert.equal((markup.match(/<button/g) ?? []).length, 1);
  assert.match(markup, /aria-label="Preview random_1.txt"/);
  assert.match(markup, /href="https:\/\/example.com\/a.txt"/);
  assert.doesNotMatch(markup, /ai-markdown-file-link-unavailable/);
});

test("unavailable local links keep their target without presenting an action", () => {
  const { markup } = localLinkMarkup(
    "[系统文件](/etc/my%20hosts)",
    () => ({ unavailable: "Can't open: outside the current workspace" }),
    [],
  );
  assert.doesNotMatch(markup, /<button|<a\b|href=/);
  assert.match(
    markup,
    /<span role="link" aria-disabled="true" aria-describedby="([^"]+)" tabindex="0" class="[^"]*ai-markdown-file-link-unavailable[^"]*"[^>]*>系统文件<\/span>/,
  );
  const id = markup.match(/aria-describedby="([^"]+)"/)[1];
  assert.match(
    markup,
    new RegExp(
      `<span id="${id}" hidden="">Can&#x27;t open: outside the current workspace /etc/my hosts</span>`,
    ),
  );
});

test("provisional and resolver-free Markdown keep local links inert", () => {
  const inert = renderToStaticMarkup(
    createElement(
      Markdown,
      {
        interactive: false,
        localLinks: () => assert.fail("provisional output is not resolved"),
      },
      "[文件](report.txt)",
    ),
  );
  assert.equal(
    inert,
    '<div class="ai-markdown"><p><span>文件</span></p></div>',
  );
  const unresolved = referenceMarkup("[文件](missing.txt)");
  assert.match(unresolved, /<span>文件<\/span>/);
  assert.doesNotMatch(unresolved, /role="link"|<button/);
});

test("Workspace file links map local destinations to Host-acceptable relative paths", () => {
  const root = "/Users/me/ws";
  const path = (destination, workspaceRoot = root) =>
    resolveWorkspaceFileLink(destination, workspaceRoot);
  for (const [destination, expected] of [
    ["p0-file-manifest.csv", "p0-file-manifest.csv"],
    ["./out/./report.txt", "out/report.txt"],
    ["out/tmp/../report.txt", "out/report.txt"],
    ["my%20report.txt", "my report.txt"],
    ["my report.txt", "my report.txt"],
    ["100%.txt", "100%.txt"],
    ["report.md#L10", "report.md"],
    ["report.md?plain=1", "report.md"],
    ["notes%23draft.md", "notes#draft.md"],
    ["/Users/me/ws/out/report.txt", "out/report.txt"],
    ["/Users/me/ws/sub/../report.txt", "report.txt"],
    ["file:///Users/me/ws/a%20b.txt", "a b.txt"],
    ["file://localhost/Users/me/ws/a.txt", "a.txt"],
    ["报告/结果.md", "报告/结果.md"],
  ])
    assert.deepEqual(
      path(destination),
      { kind: "path", path: expected },
      destination,
    );

  for (const [destination, reason, workspaceRoot = root] of [
    ["../outside.txt", "outside_workspace"],
    ["out/../../outside.txt", "outside_workspace"],
    ["/etc/hosts", "outside_workspace"],
    ["/Users/me/ws2/report.txt", "outside_workspace"],
    ["/Users/me/ws/../other/report.txt", "outside_workspace"],
    ["/Users/me/report.txt", "outside_workspace"],
    ["C:\\ws\\report.txt", "outside_workspace"],
    ["/Users/me/ws/report.txt", "workspace_unavailable", null],
    ["file:///Users/me/ws/a.txt", "workspace_unavailable", null],
    ["file://server/share/a.txt", "unsupported_path"],
    ["file:report.txt", "unsupported_path"],
    ["~/report.txt", "unsupported_path"],
    ["src/main.ts:42", "unsupported_path"],
    ["out\\report.txt", "unsupported_path"],
    ["out//report.txt", "unsupported_path"],
    ["out/", "unsupported_path"],
    ["./", "unsupported_path"],
    ["/Users/me/ws", "unsupported_path"],
    ["/Users/me/ws/", "unsupported_path"],
    ["bad%0Aname.txt", "unsupported_path"],
    [`${"a/".repeat(64)}b.txt`, "unsupported_path"],
    [`${"界".repeat(1366)}.txt`, "unsupported_path"],
  ])
    assert.deepEqual(
      path(destination, workspaceRoot),
      { kind: "unavailable", reason },
      destination,
    );
  // Relative destinations do not need the publishable root.
  assert.deepEqual(path("report.txt", null), {
    kind: "path",
    path: "report.txt",
  });
});

test("Windows Workspace roots accept drive paths, either separator and any letter case", () => {
  const root = "C:\\Users\\Me\\Project";
  for (const [destination, expected] of [
    ["C:\\Users\\Me\\Project\\out\\report.txt", "out/report.txt"],
    ["c:/users/me/project/out/report.txt", "out/report.txt"],
    ["file:///C:/Users/Me/Project/a%20b.txt", "a b.txt"],
    ["out\\report.txt", "out/report.txt"],
  ])
    assert.deepEqual(
      resolveWorkspaceFileLink(destination, root),
      { kind: "path", path: expected },
      destination,
    );
  for (const destination of ["D:\\Project\\a.txt", "/Users/Me/Project/a.txt"])
    assert.deepEqual(
      resolveWorkspaceFileLink(destination, root),
      { kind: "unavailable", reason: "outside_workspace" },
      destination,
    );
  assert.deepEqual(resolveWorkspaceFileLink("out/a:b.txt", root), {
    kind: "unavailable",
    reason: "unsupported_path",
  });
});
