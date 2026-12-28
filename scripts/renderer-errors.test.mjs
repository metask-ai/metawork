import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { JSDOM } from "jsdom";
import { createServer } from "vite";
import { createElement } from "react";

const fixture = JSON.parse(
  readFileSync(
    new URL("../src/bridge/renderer_error.fixture", import.meta.url),
  ),
);
const dom = new JSDOM('<div id="root"></div>', { url: "zero://app/" });
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  ErrorEvent: dom.window.ErrorEvent,
});
const { render, waitFor, cleanup } =
  await import("./renderer-testing-library.mjs");

// Fail during main's module evaluation, before there is a native transport.
// The module also emits an error while loading to exercise listener ordering.
const vite = await createServer({
  root: "frontend",
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
  plugins: [
    {
      name: "fail-main-module",
      enforce: "pre",
      load(id) {
        if (id.endsWith("/src/main.tsx"))
          return `
      window.dispatchEvent(new ErrorEvent("error", {
        error:new Error("private-log-sentinel"), filename:"zero://app/assets/main-AbCd0123.js?private-log-sentinel",
        lineno:12, colno:4
      }));
      JSON.parse("private-log-sentinel");
    `;
      },
    },
  ],
});
test.after(async () => {
  cleanup();
  await vite.close();
  dom.window.close();
});

test("bootstrap captures module evaluation and flushes both errors when the native transport arrives", async () => {
  const seen = [];
  let moduleRaisedError = false;
  const listener = () => {
    moduleRaisedError = true;
  };
  window.addEventListener("error", listener, { once: true });
  await vite.ssrLoadModule("/src/bootstrap.ts");
  await waitFor(() => assert(moduleRaisedError));
  let attempts = 0;
  window.zero = {
    invoke: async (command, payload) => {
      assert.equal(command, "metawork.renderer.reportError");
      if (++attempts === 1)
        throw new Error("native-sdk bridge transport is unavailable");
      seen.push(payload);
      return {};
    },
  };
  await waitFor(() => assert.equal(seen.length, 2));
  assert.equal(attempts, 3);
  assert.deepEqual(seen[0], fixture);
  assert.equal(seen[1].kind, "module");
  assert.equal(seen[1].name, "SyntaxError");
  assert.ok(seen[1].messageBytes > 0);
  assert.equal(seen[1].message, null);
  assert.doesNotMatch(JSON.stringify(seen), /private-log-sentinel|zero:\/\//);
});

test("a Host refusal consumes only the rejected report", async () => {
  const reports = [];
  window.zero = {
    invoke: async (_, report) => {
      reports.push(report);
      if (reports.length === 1)
        throw Object.assign(new Error("InvalidBridgePayload"), {
          code: "handler_failed",
        });
    },
  };
  for (const line of [1, 2])
    window.dispatchEvent(
      new ErrorEvent("error", {
        error: new TypeError(),
        filename: "zero://app/assets/main-AbCd0123.js",
        lineno: line,
        colno: 1,
      }),
    );
  await waitFor(() =>
    assert.deepEqual(
      reports.map((report) => report.location.line),
      [1, 2],
    ),
  );
});

test("the top-level boundary catches a first-render exception", async () => {
  const { RendererErrorBoundary } = await vite.ssrLoadModule(
    "/src/app/RendererErrorBoundary.tsx",
  );
  const seen = [];
  window.zero = {
    invoke: async (_, payload) => {
      seen.push(payload);
    },
  };
  function Broken() {
    const error = new TypeError("private-log-sentinel");
    error.stack = "Broken@zero://app/assets/main-AbCd0123.js:8:22";
    throw error;
  }
  const { container } = render(
    createElement(RendererErrorBoundary, null, createElement(Broken)),
    { onCaughtError: () => {} },
  );
  await waitFor(() => assert.equal(seen.length, 1));
  assert.equal(container.innerHTML, "");
  assert.deepEqual(seen[0], {
    kind: "render",
    name: "TypeError",
    location: { file: "main", line: 8, column: 22 },
    message: null,
    messageBytes: 20,
    taskId: null,
  });
});

test("rejections disclose only audited constructor text, on a UTF-8 boundary", async () => {
  const { installRendererErrorCapture } =
    await import("../frontend/src/services/renderer-errors.ts");
  const { AttachmentCleanupError } =
    await import("../frontend/src/services/attachment-receive.ts");
  const { RendererBridgeContractError, TaskDetailContractError } =
    await import("../frontend/src/contracts/contract-error.ts");
  const { MetaWorkError } =
    await import("../frontend/src/contracts/metawork-error.ts");
  // A new document has one listener installation and its own queue.
  const page = new JSDOM("", { url: "zero://app/" });
  const previous = globalThis.window;
  globalThis.window = page.window;
  try {
    installRendererErrorCapture();
    const seen = [];
    window.zero = {
      invoke: async (_, payload) => {
        seen.push(payload);
      },
    };
    const original = new AttachmentCleanupError();
    original.message = "private-log-sentinel";
    const diagnostic = new RendererBridgeContractError(
      "invalid_response",
      "private-log-sentinel",
    );
    const spoof = new Error("private-log-sentinel");
    spoof.name = "AttachmentCleanupError";
    spoof.stack =
      "at external (https://external.invalid/assets/main-AbCd0123.js:1:1)";
    class LongDiagnostic extends MetaWorkError {
      constructor() {
        super("AttachmentCleanupError", "a".repeat(511) + "界", true);
      }
    }
    // What the decoder says of a Task's content: the field and its rule.
    const refused = new TaskDetailContractError(
      "160",
      "1",
      "2",
      "Invalid Host contract at $.taskPage.task: rule",
    );
    refused.message = "private-log-sentinel";
    for (const reason of [
      original,
      diagnostic,
      spoof,
      new LongDiagnostic(),
      refused,
    ]) {
      window.dispatchEvent(
        Object.assign(new window.Event("unhandledrejection"), { reason }),
      );
    }
    await waitFor(() => assert.equal(seen.length, 5));
    assert(seen.every((report) => report.kind === "unhandledrejection"));
    assert.equal(seen[0].message, "Attachment cleanup could not be confirmed");
    assert.equal(seen[1].name, "RendererBridgeContractError");
    assert.equal(seen[1].message, null);
    assert.equal(seen[2].location, null);
    assert.equal(seen[2].message, null);
    assert.equal(seen[3].messageBytes, 514);
    assert.equal(seen[3].message, "a".repeat(511));
    assert.equal(seen[4].name, "TaskDetailContractError");
    assert.equal(
      seen[4].message,
      "Renderer Bridge contract failed: Invalid Host contract at $.taskPage.task: rule",
    );
    assert.deepEqual(
      seen.map((report) => report.taskId),
      [null, null, null, null, "160"],
    );
    assert.doesNotMatch(
      JSON.stringify(seen),
      /private-log-sentinel|external\.invalid/,
    );
  } finally {
    page.window.close();
    globalThis.window = previous;
  }
});
