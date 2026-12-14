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

function render(locale, text, first = 1, last = 1, total = 1) {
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
        excerpt: { text, first, last, total },
      }),
    ),
  );
}

test("a session the preview shows whole carries no truncation note", () => {
  for (const transcript of [
    "short session\n",
    "x".repeat(transcriptPreviewCharacters),
  ]) {
    const zh = render("zh-CN", transcript);
    assert.doesNotMatch(zh, /仅预览/u);
    assert.ok(zh.includes(transcript));
    assert.doesNotMatch(render("en-US", transcript), /Showing/u);
  }
});

test("the preview names the latest turns or the historical range and makes the full upload clear", () => {
  assert.match(
    render("zh-CN", "recent", 28, 32, 32),
    /仅预览最近 5 轮对话，共 32 轮。发送报告时将附上完整会话。/u,
  );
  assert.match(
    render("zh-CN", "earlier", 3, 7, 32),
    /仅预览第 3–7 轮对话，共 32 轮/u,
  );
  assert.match(
    render("zh-CN", "first", 1, 1, 32),
    /仅预览第 1 轮对话，共 32 轮/u,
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
      "仅预览第 6 轮的前 200,000 个字符，共 8 轮。发送报告时将附上完整会话。",
    ),
  );
  // The preview itself stops where the note says.
  const shown = zh.match(/<pre[^>]*>(x*)<\/pre>/u)?.[1];
  assert.equal(shown?.length, transcriptPreviewCharacters);
  // The note comes before the preview.
  assert.ok(zh.indexOf("仅预览") < zh.indexOf("<details>"));
  assert.ok(
    render("en-US", transcript, 6, 6, 8).includes(
      "Showing the first 200,000 characters of turn 6 of 8. The full conversation will be sent.",
    ),
  );
});
