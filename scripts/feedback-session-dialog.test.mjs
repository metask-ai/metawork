import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useEffect } from "react";
import { createServer } from "vite";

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
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  MutationObserver: dom.window.MutationObserver,
  CustomEvent: dom.window.CustomEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

if (!HTMLElement.prototype.hasPointerCapture)
  HTMLElement.prototype.hasPointerCapture = () => false;
if (!HTMLElement.prototype.setPointerCapture)
  HTMLElement.prototype.setPointerCapture = () => undefined;
if (!HTMLElement.prototype.releasePointerCapture)
  HTMLElement.prototype.releasePointerCapture = () => undefined;

const { cleanup, render, screen } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { useFeedbackReports } = await vite.ssrLoadModule(
  "/src/features/feedback/FeedbackReports.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const task = { id: "9", binding: { model: "glm-5.3" } };

function Harness({ client }) {
  const { controls, dialog } = useFeedbackReports(client, false);
  useEffect(() => controls.open({ kind: "bug", task }), [controls]);
  return dialog;
}

function open(session) {
  const calls = { exported: [], previewed: [], submitted: [], snapshots: 0 };
  const client = {
    describeFeedback: async () => ({ crashBytes: null }),
    exportFeedbackSession: async (key, taskId) => {
      calls.exported.push({ key, taskId });
      return { requestId: "1", ...session };
    },
    previewFeedbackSession: async (key, name) => {
      calls.previewed.push({ key, name });
      return { text: '{"role":"user","blocks":[]}\n', truncated: true };
    },
    fetchSnapshot: async () => {
      calls.snapshots += 1;
      return {
        securityEpoch: "1",
        historyEpoch: "1",
        taskPage: {
          runManifest: [{ id: "1", contentVersion: "1" }],
          task: {
            id: "9",
            runs: [
              {
                id: "1",
                input: { kind: "text", text: "ask", redacted: false },
                additionalInputs: [],
                toolLog: { count: "0", revision: "0" },
                output: { commentary: [], response: "answer", provisional: "" },
              },
            ],
          },
        },
        historyPage: null,
      };
    },
    readRunProcess: async () => {
      throw new Error("no tools");
    },
    submitFeedback: async (report, delivery) => {
      calls.submitted.push({ report, delivery });
      return { requestId: "2", state: "sent", reportId: "FB-1" };
    },
  };
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(Harness, { client }),
    ),
  );
  return calls;
}

async function preview(user) {
  await user.type(
    await screen.findByRole("textbox", { name: "Description" }),
    "edited the wrong file",
  );
  await user.click(screen.getByRole("checkbox"));
  await user.click(screen.getByRole("button", { name: "Preview" }));
}

test("a saved-session Task previews AgentCore's export and uploads it only after confirmation", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = open({
    state: "ready",
    files: [
      { name: "transcript.jsonl", bytes: "2048", maskedLines: "3" },
      { name: "meta.json", bytes: "19", maskedLines: "0" },
    ],
  });
  await preview(user);

  assert.ok(await screen.findByText(/full session record AgentCore keeps/u));
  assert.ok(screen.getByText("transcript.jsonl"));
  assert.ok(screen.getByText("meta.json"));
  assert.ok(screen.getByText("3 lines masked"));
  assert.equal(screen.queryByText("0 lines masked"), null);
  assert.ok(screen.getByText(/Only the start is shown here/u));
  assert.equal(calls.exported.length, 1);
  assert.equal(calls.exported[0].taskId, "9");
  assert.deepEqual(calls.previewed, [
    { key: calls.exported[0].key, name: "transcript.jsonl" },
  ]);
  // The projected transcript is not built for a Task that has a saved session.
  assert.equal(calls.snapshots, 0);
  assert.equal(calls.submitted.length, 0);

  await user.click(screen.getByRole("button", { name: "Upload" }));
  assert.equal(calls.submitted.length, 0);
  const confirm = await screen.findByRole("alertdialog");
  await user.click(
    [...confirm.querySelectorAll("button")].find(
      (button) => button.textContent === "Upload",
    ),
  );
  assert.ok(await screen.findByText("Thanks. Report FB-1 was sent."));
  assert.equal(calls.submitted.length, 1);
  const { report, delivery } = calls.submitted[0];
  assert.equal(delivery, "upload");
  assert.equal(report.session, true);
  assert.equal(report.transcript, undefined);
  assert.equal(report.key, calls.exported[0].key);
});

test("a Task without a saved session still attaches the projected transcript", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = open({ state: "none", files: [] });
  await preview(user);

  assert.ok(await screen.findByText(/the one shown in MetaWork/u));
  assert.equal(calls.previewed.length, 0);
  assert.equal(calls.snapshots, 1);
  await user.click(screen.getByRole("button", { name: "Upload" }));
  const confirm = await screen.findByRole("alertdialog");
  await user.click(
    [...confirm.querySelectorAll("button")].find(
      (button) => button.textContent === "Upload",
    ),
  );
  await screen.findByText("Thanks. Report FB-1 was sent.");
  const { report } = calls.submitted[0];
  assert.equal(report.session, false);
  assert.match(report.transcript, /"text":"ask"/u);
});

for (const [state, message] of [
  ["missing", /has no saved session yet/u],
  ["too_large", /larger than 32 MB/u],
  ["unavailable", /could not be exported/u],
]) {
  test(`a session export that is ${state} sends nothing and returns to the form`, async () => {
    const user = userEvent.setup({ document: dom.window.document });
    const calls = open({ state, files: [] });
    await preview(user);

    assert.ok(await screen.findByText(message));
    assert.equal(calls.snapshots, 0);
    assert.equal(calls.submitted.length, 0);
    await user.click(screen.getByRole("button", { name: "Back" }));
    assert.ok(await screen.findByRole("button", { name: "Preview" }));
    assert.equal(
      screen.getByRole("textbox", { name: "Description" }).value,
      "edited the wrong file",
    );
  });
}
