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

const { TranscriptPreview, transcriptPreviewCharacters } =
  await vite.ssrLoadModule("/src/features/feedback/FeedbackReports.tsx");
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.after(async () => {
  await vite.close();
});

function render(locale, transcript) {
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
      createElement(TranscriptPreview, { transcript }),
    ),
  );
}

test("a session the preview shows whole carries no truncation note", () => {
  for (const transcript of [
    "short session\n",
    "x".repeat(transcriptPreviewCharacters),
  ]) {
    const zh = render("zh-CN", transcript);
    assert.doesNotMatch(zh, /预览只显示/u);
    assert.ok(zh.includes(transcript));
    assert.doesNotMatch(render("en-US", transcript), /The preview shows/u);
  }
});

test("a session the preview cuts says how much it shows, in the locale's numbers", () => {
  const transcript = "x".repeat(transcriptPreviewCharacters + 34_567);
  const zh = render("zh-CN", transcript);
  assert.ok(
    zh.includes(
      "预览只显示前 200,000 个字符（共 234,567 个），上传的是完整内容。",
    ),
  );
  // The preview itself stops where the note says.
  const shown = zh.match(/<pre[^>]*>(x*)<\/pre>/u)?.[1];
  assert.equal(shown?.length, transcriptPreviewCharacters);
  // The note comes before the preview.
  assert.ok(zh.indexOf("预览只显示") < zh.indexOf("<details>"));
  assert.ok(
    render("en-US", transcript).includes(
      "The preview shows the first 200,000 of 234,567 characters. The full conversation is uploaded.",
    ),
  );
});
