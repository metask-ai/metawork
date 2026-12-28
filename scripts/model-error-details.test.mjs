import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

import { enUS } from "../frontend/src/i18n/messages/en-US.ts";
import { zhCN } from "../frontend/src/i18n/messages/zh-CN.ts";
import {
  runToolsCacheFor,
  runToolsLoaderFor,
  withToolSummaries,
  withToolSummary,
} from "./test-support/run-tools-fixture.mjs";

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
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => undefined;
if (!HTMLElement.prototype.scrollTo)
  HTMLElement.prototype.scrollTo = () => undefined;
globalThis.CSS ??= { escape: (value) => value.replace(/["\\]/g, "\\$&") };

const { cleanup, render, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { TaskContent } = await vite.ssrLoadModule(
  "/src/features/tasks/TaskContent.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.beforeEach(() => {
  window.localStorage.clear();
  window.sessionStorage.clear();
});
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function baseModelError(overrides = {}) {
  return {
    agentRunId: "900",
    category: "connection",
    message: "Could not reach the model endpoint: ConnectionRefused.",
    code: null,
    type: null,
    requestId: null,
    httpStatus: null,
    retry: "retryable",
    retryAfterMs: null,
    attempts: "3",
    truncated: false,
    hostRedacted: false,
    hostTruncated: false,
    source: "custom_provider",
    ...overrides,
  };
}

function failedTask(modelError, feedback = { guidance: "none", reason: null }) {
  const failedRun = {
    id: "9",
    conversationCoverage: "included",
    editAdmitted: false,
    recovery: null,
    forgotten: false,
    contextCompacted: false,
    phase: "failed",
    execution: {
      generation: "7",
      protocol: "anthropic_messages",
      model: "fixture-model",
    },
    input: {
      kind: "text",
      text: "Check the network",
      redacted: false,
    },
    output: {
      commentary: [],
      response: "",
      responseKind: null,
      provisional: "",
      redacted: false,
      provisionalRedacted: false,
    },
    activity: null,
    submittedAtUnixMs: null,
    finishedAtUnixMs: null,
    instructions: null,
    memory: null,
    elapsedMs: "12000",
    terminal: {
      outcome: "failed",
      cause: "provider_failure",
      diagnosticDisposition: "absent",
      recordingIncomplete: false,
      environmentFault: null,
      modelError,
      feedback,
      executionLoss: null,
    },
    usage: { input: "0", output: "0", cacheRead: "0", cacheCreation: "0" },
    additionalInputs: [],
    tools: [],
    outputs: [],
  };

  return {
    approvalMode: "manual",
    permissionReviewState: "idle",
    permissionReviewExplanation: null,
    id: "3",
    recentOrder: "1",
    title: "Network failure card",
    workspaceId: "1",
    binding: {},
    mcpAuthority: { kind: "unavailable", selection: null },
    lifecycle: "open",
    deletionStatus: "idle",
    continuationAvailable: true,
    archived: false,
    activeOperation: null,
    approvalChange: null,
    currentRunId: "0",
    currentRunPhase: null,
    context: { usage: null, pressure: null },
    inputSubmissions: [],
    runs: [withToolSummary(failedRun)],
    compacts: [],
    pendingUi: null,
    uiHistory: [],
  };
}

function renderFailedCard(modelError, locale = "zh-CN", feedback) {
  const value = failedTask(modelError, feedback);
  return render(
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
        task: withToolSummaries(value),
        runToolsCache: runToolsCacheFor(value),
        loadRunTools: runToolsLoaderFor(value.runs),
        snapshotReceivedAt: null,
        revision: "1",
        synchronized: true,
        responseDisabled: false,
        fileChangesEnabled: false,
        onPreviewFile() {},
        onReviewFileChanges() {},
        onRespond() {},
        renderPendingUi() {
          return null;
        },
      }),
    ),
  );
}

async function withClipboard(value, fn) {
  const original = Object.getOwnPropertyDescriptor(
    dom.window.navigator,
    "clipboard",
  );
  Object.defineProperty(dom.window.navigator, "clipboard", {
    configurable: true,
    value,
  });
  try {
    return await fn();
  } finally {
    if (original) {
      Object.defineProperty(dom.window.navigator, "clipboard", original);
    } else {
      delete dom.window.navigator.clipboard;
    }
  }
}

test("model error technical detail and connection guidance keys exist with matching copy in en-US and zh-CN", () => {
  const expected = {
    "run.model_error.connection_guidance": [
      "Check your network connection. If you use a custom model, also verify the request URL.",
      "请检查网络连接。使用自定义模型时，也请核对请求地址。",
    ],
    "run.model_error.details": ["Technical details", "详细信息"],
    "run.model_error.copy_details": ["Copy details", "复制详细信息"],
    "run.model_error.detail.message": ["Message", "原始信息"],
    "run.model_error.detail.code": ["Error code", "错误码"],
    "run.model_error.detail.http_status": ["HTTP status", "HTTP 状态"],
    "run.model_error.detail.request_id": ["Request ID", "请求 ID"],
    "run.model_error.detail.attempts": ["Attempts", "尝试次数"],
  };
  for (const [id, [enText, zhText]] of Object.entries(expected)) {
    assert.equal(enUS[id], enText, id);
    assert.equal(zhCN[id], zhText, id);
  }
});

test("core connection, transport timeout, and stream_interrupted collapse technical details with custom chevron and copy, and only connection shows network guidance", async () => {
  const cases = [
    {
      category: "connection",
      headlineKey: "run.model_error.category.connection",
      message: "Could not reach the model endpoint: ConnectionRefused.",
      code: null,
      type: null,
      httpStatus: null,
      requestId: null,
      attempts: "10",
      expectConnectionGuidance: true,
    },
    {
      category: "timeout",
      headlineKey: "run.model_error.category.timeout",
      message:
        "No response head within 120023 ms (limit 120000 ms); the client closed the connection.",
      code: null,
      type: null,
      httpStatus: null,
      requestId: null,
      attempts: "3",
      expectConnectionGuidance: false,
    },
    {
      category: "timeout",
      headlineKey: "run.model_error.category.timeout",
      message:
        "No model output for 120000 ms (limit 120000 ms); the client closed the connection.",
      code: null,
      type: null,
      httpStatus: 200,
      requestId: "req-timeout-1",
      attempts: "2",
      expectConnectionGuidance: false,
    },
    {
      category: "stream_interrupted",
      headlineKey: "run.model_error.category.stream_interrupted",
      message:
        "The response stream ended before it reported how it stopped. <b>raw</b>",
      code: null,
      type: null,
      httpStatus: 200,
      requestId: "req-stream-2",
      attempts: "3",
      expectConnectionGuidance: false,
    },
  ];

  for (const locale of ["zh-CN", "en-US"]) {
    for (const item of cases) {
      const user = userEvent.setup({ document: dom.window.document });
      const error = baseModelError({
        category: item.category,
        message: item.message,
        code: item.code,
        type: item.type,
        httpStatus: item.httpStatus,
        requestId: item.requestId,
        attempts: item.attempts,
      });
      const view = renderFailedCard(error, locale);
      const notice = view.container.querySelector(".run-terminal-activity");

      assert.equal(
        notice.querySelector(".ai-activity-copy > p").textContent,
        translate(locale, item.headlineKey),
      );
      assert.equal(
        notice.querySelector(".run-service-message")?.textContent ?? null,
        null,
      );
      assert.equal(notice.textContent.includes(item.message), false);
      assert.equal(
        notice.textContent.includes(
          translate(locale, "run.model_error.connection_guidance"),
        ),
        item.expectConnectionGuidance,
        `${locale} ${item.category} connection guidance presence`,
      );

      const details = notice.querySelector("details.run-error-details");
      assert.ok(details, `${item.category} should render details disclosure`);
      assert.equal(details.open, false);
      const summary = details.querySelector("summary");
      assert.equal(
        summary.textContent,
        translate(locale, "run.model_error.details"),
      );
      const chevron = summary.querySelector(".run-error-details-chevron");
      assert.ok(chevron, "summary renders a custom disclosure chevron");
      assert.equal(chevron.getAttribute("aria-hidden"), "true");
      assert.ok(chevron.querySelector("svg"), "chevron contains an SVG icon");
      assert.equal(
        within(notice).queryAllByRole("button", {
          name: translate(locale, "run.model_error.copy_details"),
        }).length,
        0,
      );

      await user.click(summary);
      assert.equal(details.open, true);
      assert.equal(
        notice.querySelector(".run-service-message")?.textContent,
        item.message,
      );
      assert.equal(notice.querySelectorAll("b").length, 0);
      assert.equal(
        details.textContent.includes(
          translate(locale, "run.model_error.detail.code"),
        ),
        false,
      );
      assert.ok(details.textContent.includes(item.attempts));
      if (item.httpStatus !== null) {
        assert.ok(details.textContent.includes(String(item.httpStatus)));
      } else {
        assert.equal(
          details.textContent.includes(
            translate(locale, "run.model_error.detail.http_status"),
          ),
          false,
        );
      }
      if (item.requestId !== null) {
        assert.ok(details.textContent.includes(item.requestId));
      } else {
        assert.equal(
          details.textContent.includes(
            translate(locale, "run.model_error.detail.request_id"),
          ),
          false,
        );
      }

      const copied = [];
      await withClipboard(
        {
          async writeText(text) {
            copied.push(text);
          },
        },
        async () => {
          const copyButton = within(details).getByRole("button", {
            name: translate(locale, "run.model_error.copy_details"),
          });
          await user.click(copyButton);
          assert.equal(copied.length, 1);
          assert.ok(copied[0].includes(item.message));
          assert.ok(copied[0].includes(item.attempts));
          if (item.httpStatus !== null) {
            assert.ok(copied[0].includes(String(item.httpStatus)));
          }
          if (item.requestId !== null) {
            assert.ok(copied[0].includes(item.requestId));
          }
          assert.equal(copyButton.dataset.copyState, "copied");
          assert.equal(
            copyButton.textContent,
            translate(locale, "copy.copied"),
          );
        },
      );

      await user.click(summary);
      assert.equal(details.open, false);
      assert.equal(
        notice.querySelector(".run-service-message")?.textContent ?? null,
        null,
      );
      assert.equal(document.activeElement === summary, true);
      view.unmount();
    }
  }
});

test("provider-authored timeout explanations (HTTP 504 and in-stream timeout_error) remain directly visible", () => {
  const providerTimeouts = [
    {
      label: "HTTP 504 with provider explanation",
      error: baseModelError({
        category: "timeout",
        httpStatus: 504,
        code: null,
        type: null,
        requestId: "req-504",
        message:
          "This model queue is too long. Please switch to another model.",
        attempts: "1",
      }),
    },
    {
      label: "in-stream timeout_error with code/type and provider explanation",
      error: baseModelError({
        category: "timeout",
        httpStatus: 200,
        code: "timeout_error",
        type: "timeout_error",
        requestId: "req-stream-timeout",
        message:
          "Upstream model timed out while generating; try a smaller request.",
        attempts: "1",
      }),
    },
  ];

  for (const locale of ["zh-CN", "en-US"]) {
    for (const item of providerTimeouts) {
      const view = renderFailedCard(item.error, locale);
      const notice = view.container.querySelector(".run-terminal-activity");
      assert.equal(
        notice.querySelector(".ai-activity-copy > p").textContent,
        translate(locale, "run.model_error.category.timeout"),
      );
      assert.equal(
        notice.querySelector(
          ".ai-activity-copy > p + span .run-service-message",
        )?.textContent,
        item.error.message,
        `${locale} ${item.label} must remain directly visible`,
      );
      assert.equal(
        notice.querySelectorAll("details.run-error-details").length,
        0,
        `${locale} ${item.label} must not collapse`,
      );
      assert.equal(
        notice.textContent.includes(
          translate(locale, "run.model_error.connection_guidance"),
        ),
        false,
        `${locale} ${item.label} must not show connection guidance`,
      );
      view.unmount();
    }
  }
});

test("copying technical details degrades safely when navigator.clipboard is unavailable", async () => {
  for (const locale of ["zh-CN", "en-US"]) {
    const user = userEvent.setup({ document: dom.window.document });
    const view = renderFailedCard(
      baseModelError({
        category: "connection",
        message: "Could not reach the model endpoint: ConnectionRefused.",
        attempts: "2",
      }),
      locale,
    );
    const notice = view.container.querySelector(".run-terminal-activity");
    const summary = notice.querySelector("details.run-error-details summary");
    assert.ok(summary, "connection failure should render details summary");
    await user.click(summary);

    await withClipboard(undefined, async () => {
      const copyButton = within(notice).getByRole("button", {
        name: translate(locale, "run.model_error.copy_details"),
      });
      await user.click(copyButton);
      assert.equal(copyButton.dataset.copyState, "failed");
      assert.equal(copyButton.textContent, translate(locale, "copy.failed"));
    });

    view.unmount();
  }
});

test("collapsed network failures omit empty disclosure when only attempts remain or fields are fully masked", () => {
  for (const modelError of [
    baseModelError({
      category: "connection",
      message: "***",
      hostRedacted: true,
      code: null,
      httpStatus: null,
      requestId: null,
      attempts: "1",
    }),
    baseModelError({
      category: "timeout",
      message: "   \n\t ",
      code: "  ",
      httpStatus: null,
      requestId: null,
      attempts: "1",
    }),
    baseModelError({
      category: "stream_interrupted",
      message: "**** ****",
      hostRedacted: true,
      code: "***",
      httpStatus: null,
      requestId: "****",
      attempts: "3",
    }),
  ]) {
    const view = renderFailedCard(modelError, "zh-CN");
    const notice = view.container.querySelector(".run-terminal-activity");
    assert.equal(
      notice.querySelectorAll("details.run-error-details").length,
      0,
    );
    assert.equal(
      notice.querySelector(".run-service-message")?.textContent ?? null,
      null,
    );
    assert.equal(
      notice.textContent.includes(
        translate("zh-CN", "run.model_error.connection_guidance"),
      ),
      modelError.category === "connection",
    );
    view.unmount();
  }
});

test("masked code and requestId are omitted from expanded details and copied text", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const view = renderFailedCard(
    baseModelError({
      category: "stream_interrupted",
      message: "The connection dropped while the response was streaming.",
      hostRedacted: true,
      code: "***",
      httpStatus: 200,
      requestId: "**** ****",
      attempts: "2",
    }),
    "zh-CN",
  );
  const notice = view.container.querySelector(".run-terminal-activity");
  const details = notice.querySelector("details.run-error-details");
  assert.ok(details, "stream_interrupted should render details disclosure");
  await user.click(details.querySelector("summary"));

  assert.equal(
    details.textContent.includes(
      translate("zh-CN", "run.model_error.detail.code"),
    ),
    false,
  );
  assert.equal(
    details.textContent.includes(
      translate("zh-CN", "run.model_error.detail.request_id"),
    ),
    false,
  );
  assert.equal(details.textContent.includes("***"), false);

  const copied = [];
  await withClipboard(
    {
      async writeText(text) {
        copied.push(text);
      },
    },
    async () => {
      const copyButton = within(details).getByRole("button", {
        name: translate("zh-CN", "run.model_error.copy_details"),
      });
      await user.click(copyButton);
    },
  );
  assert.equal(copied.length, 1);
  assert.equal(copied[0].includes("***"), false);
  assert.equal(
    copied[0].includes(translate("zh-CN", "run.model_error.detail.code")),
    false,
  );
  assert.equal(
    copied[0].includes(translate("zh-CN", "run.model_error.detail.request_id")),
    false,
  );
  assert.ok(
    copied[0].includes(
      "The connection dropped while the response was streaming.",
    ),
  );
  assert.ok(copied[0].includes("200"));
  assert.ok(copied[0].includes("2"));
  view.unmount();
});

test("business and provider failure categories keep their service message directly visible without collapsing", () => {
  const directCategories = [
    {
      category: "payment_required",
      message: "Insufficient balance; please top up your account.",
    },
    {
      category: "not_found",
      message: "Model gpt-nonexistent does not exist.",
    },
    {
      category: "invalid_request",
      message: "Unsupported parameter: temperature must be <= 1.",
    },
    {
      category: "context_window",
      message: "Prompt exceeds the 200k context limit.",
    },
    {
      category: "output_limit",
      message: "Maximum output tokens reached.",
    },
    {
      category: "authentication",
      message: "Invalid API key provided.",
    },
    {
      category: "permission",
      message: "Your key does not have permission for this model.",
    },
    {
      category: "rate_limited",
      message: "Rate limit exceeded: 60 requests per minute.",
    },
    {
      category: "overloaded",
      message: "Upstream model service is overloaded.",
    },
    {
      category: "server_error",
      message: "ConnectionRefused upstream timeout inside server_error",
    },
    {
      category: "unknown",
      message: "Unexpected provider error detail.",
    },
  ];

  for (const locale of ["zh-CN", "en-US"]) {
    for (const item of directCategories) {
      const view = renderFailedCard(
        baseModelError({
          category: item.category,
          message: item.message,
          httpStatus: 400,
          attempts: "1",
        }),
        locale,
      );
      const notice = view.container.querySelector(".run-terminal-activity");
      assert.equal(
        notice.querySelector(".ai-activity-copy > p").textContent,
        translate(locale, `run.model_error.category.${item.category}`),
      );
      assert.equal(
        notice.querySelector(
          ".ai-activity-copy > p + span .run-service-message",
        )?.textContent,
        item.message,
        `${locale} ${item.category} must keep service message directly visible`,
      );
      assert.equal(
        notice.querySelectorAll("details.run-error-details").length,
        0,
        `${locale} ${item.category} must not collapse`,
      );
      view.unmount();
    }

    const metaskReasons = [
      {
        category: "payment_required",
        reason: "metask_insufficient_balance",
        guidance: "recharge",
        message: "可用余额和套餐额度不足，请充值后再试",
      },
      {
        category: "permission",
        reason: "metask_account_suspended",
        guidance: "none",
        message: "account suspended",
      },
      {
        category: "permission",
        reason: "metask_vip_level_required",
        guidance: "membership",
        message: "This model requires VIP 3 or above.",
      },
      {
        category: "rate_limited",
        reason: "metask_concurrency_limited",
        guidance: "none",
        message: "Concurrency limit reached.",
      },
    ];
    for (const item of metaskReasons) {
      const view = renderFailedCard(
        baseModelError({
          source: "metask",
          category: item.category,
          message: item.message,
          attempts: "1",
        }),
        locale,
        { guidance: item.guidance, reason: item.reason },
      );
      const notice = view.container.querySelector(".run-terminal-activity");
      assert.equal(
        notice.querySelector(".ai-activity-copy > p").textContent,
        translate(locale, `run.model_error.reason.${item.reason}`),
      );
      assert.equal(
        notice.querySelector(
          ".ai-activity-copy > p + span .run-service-message",
        )?.textContent,
        item.message,
      );
      assert.equal(
        notice.querySelectorAll("details.run-error-details").length,
        0,
      );
      view.unmount();
    }
  }
});
