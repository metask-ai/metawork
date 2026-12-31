import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { TranscriptPreview } = await vite.ssrLoadModule(
  "/src/features/feedback/FeedbackReports.tsx",
);
const { transcriptPreviewCharacters } = await vite.ssrLoadModule(
  "/src/features/feedback/transcript.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.after(async () => {
  await vite.close();
});

const tool = (name, connector = {}) => ({
  name,
  mcpToolName: null,
  connectorNamespace: null,
  approvalRequestId: null,
  ...connector,
});

function render(
  locale,
  text,
  first = 1,
  last = 1,
  total = 1,
  connectorNames = new Map(),
) {
  const rows = typeof text === "string" ? [{ role: "user", text }] : text;
  return renderToStaticMarkup(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale,
          setLocale() {},
          t: (id, values) => translate(locale, id, values),
        },
      },
      createElement(TranscriptPreview, {
        excerpt: {
          turns: Array.from({ length: total }, () => rows),
          first,
          last,
        },
        connectorNames,
      }),
    ),
  );
}

test("speakers and tools are distinct and conversation content stays plain text", () => {
  const html = render("zh-CN", [
    { role: "user", text: "查看文件" },
    { role: "tool_input", tool: tool("Read"), text: "notes.txt" },
    { role: "tool_output", tool: tool("Read"), text: "<b>hello</b>" },
    { role: "tool_error", tool: tool("List"), text: "无法打开" },
    { role: "assistant", text: "第一行\n第二行" },
  ]);
  assert.match(
    html,
    /你.*查看文件.*Read · 工具输入.*notes.txt.*Read · 工具输出.*&lt;b&gt;hello&lt;\/b&gt;.*List · 调用失败.*无法打开.*助手.*第一行\n第二行/su,
  );
  assert.doesNotMatch(html, /"blocks"|"role"|<b>/);
  assert.equal(html.match(/data-speaker="user"/g)?.length, 1);
});

test("a connector's tool titles its rows by its display name and keeps their text", () => {
  const alias = "mcp__mw310qa__a3a93d9e801b144047ef6e3d9778488c";
  const names = new Map([["mw310qa", "MW310QA"]]);
  for (const [mcpToolName, connectorNames, zh, en] of [
    ["qa_stamp", names, "MW310QA · qa_stamp", "MW310QA · qa_stamp"],
    ["qa_stamp", new Map(), "qa_stamp", "qa_stamp"],
    [null, names, "MW310QA", "MW310QA"],
    [null, new Map(), "连接器工具", "Connector tool"],
  ])
    for (const [locale, name] of [
      ["zh-CN", zh],
      ["en-US", en],
    ]) {
      const html = render(
        locale,
        [
          {
            role: "tool_error",
            tool: tool(alias, { mcpToolName, connectorNamespace: "mw310qa" }),
            text: `refused ${alias}`,
          },
        ],
        1,
        1,
        1,
        connectorNames,
      );
      const title = html.match(
        /<details[^>]*feedback-tool.*?<summary>(.*?)</su,
      )[1];
      assert.equal(title, translate(locale, "report.tool_error", { name }));
      // The text is what is sent, unchanged.
      assert.ok(html.includes(`refused ${alias}`));
    }
});

test("a session the preview shows whole carries no truncation note", () => {
  for (const transcript of [
    "short session\n",
    "x".repeat(transcriptPreviewCharacters),
  ]) {
    const zh = render("zh-CN", transcript);
    assert.doesNotMatch(zh, /当前显示|查看更多/u);
    assert.ok(zh.includes(transcript));
    assert.doesNotMatch(render("en-US", transcript), /Showing/u);
  }
});

test("the preview names the latest turns or the historical range and makes the full upload clear", () => {
  assert.match(
    render("zh-CN", "recent", 28, 32, 32),
    /当前显示最近 5 轮对话，共 32 轮。发送报告时将附上完整会话。/u,
  );
  assert.match(
    render("zh-CN", "earlier", 3, 7, 32),
    /当前显示第 3–7 轮对话，共 32 轮/u,
  );
  assert.match(
    render("zh-CN", "first", 1, 1, 32),
    /当前显示第 1 轮对话，共 32 轮/u,
  );
  assert.match(
    render("en-US", "recent", 4, 8, 8),
    /Showing the last 5 of 8 turns/,
  );
  assert.match(render("en-US", "earlier", 1, 3, 8), /Showing turns 1–3 of 8/);
});

test("the character cap keeps a split emoji out of the preview", () => {
  const zh = render(
    "zh-CN",
    "x".repeat(transcriptPreviewCharacters - 1) + "😀",
  );
  assert.match(zh, /199,999 个字符/);
  assert.ok(zh.isWellFormed());
});

test("an oversized turn shows the character limit and its position in the conversation", () => {
  const transcript = "x".repeat(transcriptPreviewCharacters + 34_567);
  const zh = render("zh-CN", transcript, 6, 6, 8);
  assert.ok(
    zh.includes(
      "当前显示第 6 轮的前 200,000 个字符，共 8 轮。发送报告时将附上完整会话。",
    ),
  );
  // The preview itself stops where the note says.
  const shown = zh.match(/<p>(x*)<\/p>/u)?.[1];
  assert.equal(shown?.length, transcriptPreviewCharacters);
  // The note comes before the preview.
  assert.ok(zh.indexOf("当前显示") < zh.indexOf("<details>"));
  assert.match(zh, /查看更多/u);
  assert.ok(
    render("en-US", transcript, 6, 6, 8).includes(
      "Showing the first 200,000 characters of turn 6 of 8. The full conversation will be sent.",
    ),
  );
});
