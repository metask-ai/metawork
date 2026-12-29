import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";
import {
  runToolsCacheFor,
  withToolSummaries,
} from "./test-support/run-tools-fixture.mjs";

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { TaskContent } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskContent.tsx",
);
const { returnedMessages, draftWithReturned } = await vite.ssrLoadModule(
  "/src/features/composer/returned-messages.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.after(async () => {
  await vite.close();
});

function countOccurrences(text, needle) {
  if (!needle) return 0;
  let count = 0;
  let index = 0;
  while ((index = text.indexOf(needle, index)) !== -1) {
    count += 1;
    index += needle.length;
  }
  return count;
}

function makeTask(operationId = "op-1") {
  return withToolSummaries({
    id: "1",
    runs: [],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
    activeOperation: null,
    inputSubmissions: [
      {
        submission: {
          operationId,
          anchorRunId: null,
          afterOutputCount: 0,
          receivedAtUnixMs: 1_700_000_000_000,
        },
        state: "waiting",
        reason: null,
        queue: {
          phase: "queued",
          insertable: false,
          insertBlocked: null,
          insertNotice: null,
        },
        input: {
          kind: "text",
          text: "hello turn start",
          redacted: false,
        },
      },
    ],
  });
}

function renderTask(task, turnStart, options = {}) {
  const {
    locale = "zh-CN",
    historyUnconfirmed = false,
    renderWaitingActions,
  } = options;
  const onAnswerTurnStart =
    "onAnswerTurnStart" in options
      ? options.onAnswerTurnStart
      : async () => true;
  const onCancelTurnStart =
    "onCancelTurnStart" in options ? options.onCancelTurnStart : () => {};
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
      createElement(TaskContent, {
        synchronized: true,
        task,
        turnStart,
        historyUnconfirmed,
        runToolsCache: runToolsCacheFor(task),
        revision: "1",
        responseDisabled: false,
        fileChangesEnabled: false,
        outputsEnabled: false,
        onContinueRun() {},
        onPreviewFile() {},
        onReviewFileChanges() {},
        onRespond() {},
        renderWaitingActions,
        onAnswerTurnStart,
        onCancelTurnStart,
      }),
    ),
  );
}

function counts(markup) {
  return {
    history: countOccurrences(markup, "正在确认上一次保存，稍后自动发送。"),
    starting: countOccurrences(markup, "正在开始…"),
    reading: countOccurrences(markup, "正在读取工作文件夹…"),
    question: countOccurrences(markup, "暂时读不到工作文件夹"),
    takeBack: countOccurrences(markup, "TakeBackBtn"),
  };
}

function bubbleMarker(markup, operationId = "op-1") {
  const index = markup.indexOf(`data-operation-id="${operationId}"`);
  assert.notEqual(index, -1, `missing bubble for ${operationId}`);
  const insideQueue = markup.slice(0, index).includes("composer-queue");
  const insideConversation = markup.slice(0, index).includes("ai-conversation");
  return { insideQueue, insideConversation };
}

test("before 1s only StartingLine is shown and bubble stays in conversation", () => {
  const task = makeTask("op-1");
  const markup = renderTask(task, null);
  assert.equal(countOccurrences(markup, "正在开始…"), 1);
  assert.equal(countOccurrences(markup, "正在读取工作文件夹…"), 0);
  assert.equal(countOccurrences(markup, ">取消<"), 0);
  assert.deepEqual(bubbleMarker(markup, "op-1"), {
    insideQueue: false,
    insideConversation: true,
  });
});

test("reading TurnStartCard replaces StartingLine for the same operationId", () => {
  const task = makeTask("op-1");
  const markup = renderTask(task, {
    state: "reading",
    operationId: "op-1",
    revision: "1",
    projectUnreadable: false,
    referencesUnresolved: false,
    previousUnreturned: false,
    projectReason: null,
    globalReason: null,
    skillSkipped: false,
  });
  assert.equal(countOccurrences(markup, "正在开始…"), 0);
  assert.equal(countOccurrences(markup, "正在读取工作文件夹…"), 1);
  assert.equal(countOccurrences(markup, ">取消<"), 1);
  assert.deepEqual(bubbleMarker(markup, "op-1"), {
    insideQueue: false,
    insideConversation: true,
  });
});

test("question TurnStartCard removes StartingLine for the same operationId", () => {
  const task = makeTask("op-1");
  const markup = renderTask(task, {
    state: "question",
    operationId: "op-1",
    revision: "2",
    projectUnreadable: true,
    referencesUnresolved: false,
    previousUnreturned: false,
    projectReason: null,
    globalReason: null,
    skillSkipped: false,
  });
  assert.equal(countOccurrences(markup, "正在开始…"), 0);
  assert.equal(countOccurrences(markup, "暂时读不到工作文件夹"), 1);
  assert.equal(
    countOccurrences(
      markup,
      "这条消息还没有发送。AGENTS.md 里的项目指令现在读不到，可能是磁盘或网络断开了。",
    ),
    1,
  );
  assert.deepEqual(bubbleMarker(markup, "op-1"), {
    insideQueue: false,
    insideConversation: true,
  });
});

test("TurnStartCard for another operationId does not hide StartingLine on this message", () => {
  const task = makeTask("op-1");
  for (const state of ["reading", "question"]) {
    const markup = renderTask(task, {
      state,
      operationId: "op-other",
      revision: "1",
      projectUnreadable: state === "question",
      referencesUnresolved: false,
      previousUnreturned: false,
      projectReason: null,
      globalReason: null,
      skillSkipped: false,
    });
    assert.equal(
      countOccurrences(markup, "正在开始…"),
      1,
      `state=${state} for op-other must not hide StartingLine on op-1`,
    );
  }
});

test("removing TurnStartCard while still waiting restores StartingLine without moving the bubble", () => {
  const task = makeTask("op-1");
  const before = renderTask(task, null);
  const reading = renderTask(task, {
    state: "reading",
    operationId: "op-1",
    revision: "1",
    projectUnreadable: false,
    referencesUnresolved: false,
    previousUnreturned: false,
    projectReason: null,
    globalReason: null,
    skillSkipped: false,
  });
  const after = renderTask(task, null);
  assert.equal(countOccurrences(before, "正在开始…"), 1);
  assert.equal(countOccurrences(reading, "正在开始…"), 0);
  assert.equal(countOccurrences(after, "正在开始…"), 1);
  assert.deepEqual(bubbleMarker(before, "op-1"), bubbleMarker(reading, "op-1"));
  assert.deepEqual(bubbleMarker(reading, "op-1"), bubbleMarker(after, "op-1"));
});

test("waitsForHistory with reading shows only history text and take-back action, no reading card", () => {
  const task = makeTask("op-1");
  const markup = renderTask(
    task,
    {
      state: "reading",
      operationId: "op-1",
      revision: "1",
      projectUnreadable: false,
      referencesUnresolved: false,
      previousUnreturned: false,
      projectReason: null,
      globalReason: null,
      skillSkipped: false,
    },
    {
      historyUnconfirmed: true,
      renderWaitingActions: () => createElement("button", null, "TakeBackBtn"),
    },
  );
  assert.deepEqual(counts(markup), {
    history: 1,
    starting: 0,
    reading: 0,
    question: 0,
    takeBack: 1,
  });
});

test("waitsForHistory with question shows only question card, then history text returns after answer", () => {
  const task = makeTask("op-1");
  const opts = {
    historyUnconfirmed: true,
    renderWaitingActions: () => createElement("button", null, "TakeBackBtn"),
  };
  const questionMarkup = renderTask(
    task,
    {
      state: "question",
      operationId: "op-1",
      revision: "2",
      projectUnreadable: true,
      referencesUnresolved: false,
      previousUnreturned: false,
      projectReason: null,
      globalReason: null,
      skillSkipped: false,
    },
    opts,
  );
  assert.deepEqual(counts(questionMarkup), {
    history: 0,
    starting: 0,
    reading: 0,
    question: 1,
    takeBack: 0,
  });
  const afterAnswer = renderTask(task, null, opts);
  assert.deepEqual(counts(afterAnswer), {
    history: 1,
    starting: 0,
    reading: 0,
    question: 0,
    takeBack: 1,
  });
});

test("missing turnStart callbacks keep StartingLine instead of rendering nothing", () => {
  const task = makeTask("op-1");
  for (const state of ["reading", "question"]) {
    const markup = renderTask(
      task,
      {
        state,
        operationId: "op-1",
        revision: "1",
        projectUnreadable: state === "question",
        referencesUnresolved: false,
        previousUnreturned: false,
        projectReason: null,
        globalReason: null,
        skillSkipped: false,
      },
      {
        onAnswerTurnStart: undefined,
        onCancelTurnStart: undefined,
      },
    );
    assert.deepEqual(counts(markup), {
      history: 0,
      starting: 1,
      reading: 0,
      question: 0,
      takeBack: 0,
    });
  }
});

test("returned missing-file notice shows once in zh-CN and en-US, keeps text and attachment card, and clears after retry", () => {
  const cases = [
    {
      locale: "zh-CN",
      notice: "引用的文件已不在。这条消息没有发送。",
      starting: "正在开始…",
    },
    {
      locale: "en-US",
      notice: "The referenced file is missing. This message was not sent.",
      starting: "Starting…",
    },
  ];
  for (const item of cases) {
    const task = withToolSummaries({
      id: "1",
      runs: [],
      compacts: [],
      pendingUi: null,
      uiHistory: [],
      activeOperation: null,
      inputSubmissions: [
        {
          submission: {
            operationId: "op-missing",
            anchorRunId: null,
            afterOutputCount: 0,
            receivedAtUnixMs: 1_700_000_000_000,
          },
          state: "cancelled",
          reason: null,
          queue: null,
          input: {
            kind: "multimodal",
            text: "read this note",
            skill: null,
            redacted: false,
            quotes: [],
            attachments: [
              {
                kind: "file",
                displayName: "note.txt",
                mediaType: "text/plain",
                sizeBytes: 12,
                format: null,
                reference: true,
                thumbnailAvailable: false,
                originalAvailable: false,
              },
            ],
          },
        },
      ],
    });
    const turnStart = {
      state: "returned",
      operationId: "op-missing",
      revision: "2",
      projectUnreadable: false,
      referencesUnresolved: false,
      previousUnreturned: false,
      projectReason: null,
      globalReason: null,
      skillSkipped: false,
    };
    const markup = renderTask(task, turnStart, { locale: item.locale });
    assert.equal(countOccurrences(markup, item.notice), 1);
    assert.equal(countOccurrences(markup, item.starting), 0);
    assert.equal(countOccurrences(markup, "note.txt"), 1);

    const returned = returnedMessages(task, turnStart);
    assert.equal(returned.length, 1);
    assert.equal(returned[0].missingReference, true);
    assert.equal(returned[0].input.attachments[0].displayName, "note.txt");
    const merged = draftWithReturned(returned, {
      kind: "text",
      text: "",
      quotes: [],
    });
    assert.ok(merged);
    assert.equal(merged.draft.text, "read this note");
    assert.equal(merged.draft.attachmentsReloadRequired, true);
    assert.deepEqual(merged.operationIds, ["op-missing"]);

    const cleared = renderTask(task, null, { locale: item.locale });
    assert.equal(countOccurrences(cleared, item.notice), 0);
    assert.equal(countOccurrences(cleared, item.starting), 0);
  }
});
