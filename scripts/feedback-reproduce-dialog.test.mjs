import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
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
const { ReproduceFeedbackDialog } = await vite.ssrLoadModule(
  "/src/features/feedback/ReproduceFeedback.tsx",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const folders = [
  { id: "7", epoch: "1", name: "notes" },
  { id: "8", epoch: "3", name: "site" },
];
const reportId = "FB-20261206-XBB5TQ5P";
const imported = {
  requestId: "1",
  state: "imported",
  sessionId: "000001a2431a8119c7b05379",
  messageCount: "2",
  report: {
    reportId,
    kind: "bug",
    createdAt: "2026-12-06T05:39:40.077Z",
    version: "0.3.4",
    model: "glm-5.3",
    client: [
      { name: "os", value: "macos" },
      { name: "abi_revision", value: "31" },
    ],
    diagnostics: [{ name: "http_status", value: "429" }],
  },
};

function show(answer, { openFailure = null, available = folders } = {}) {
  const calls = { reproduced: [], opened: [], closed: 0 };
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
      createElement(ReproduceFeedbackDialog, {
        folders: available,
        reproduce: async (id, folder) => {
          calls.reproduced.push({ id, folder });
          if (answer instanceof Error) throw answer;
          return answer;
        },
        open: async (session, folder) => {
          calls.opened.push({ session, folder });
          return openFailure;
        },
        onClose: () => {
          calls.closed += 1;
        },
      }),
    ),
  );
  return calls;
}

test("a report is reproduced into the chosen folder, shows what it says of itself and opens as a Task", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = show(imported);
  const start = screen.getByRole("button", { name: "Reproduce" });
  // Only a report number the service issues can be asked for.
  assert.equal(start.disabled, true);
  const input = screen.getByRole("textbox", { name: "Report number" });
  await user.type(input, "FB-2026/../x");
  assert.equal(start.disabled, true);
  await user.clear(input);
  await user.type(input, ` ${reportId} `);
  assert.equal(start.disabled, false);
  await user.click(start);

  assert.ok(await screen.findByText(/was saved in “notes”/u));
  assert.deepEqual(calls.reproduced, [{ id: reportId, folder: folders[0] }]);
  for (const text of ["0.3.4", "glm-5.3", "macos", "http_status", "429"])
    assert.ok(screen.getByText(text), text);
  assert.equal(calls.opened.length, 0);

  await user.click(screen.getByRole("button", { name: "Open as a Task" }));
  assert.deepEqual(calls.opened, [
    {
      session: {
        sessionId: imported.sessionId,
        title: reportId,
        messageCount: 2,
      },
      folder: folders[0],
    },
  ]);
  assert.equal(calls.closed, 1);
});

test("a session that could not be opened as a Task stays saved and can be opened again", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  const calls = show(imported, {
    openFailure: "saved_session.failure.unavailable",
  });
  await user.type(
    screen.getByRole("textbox", { name: "Report number" }),
    reportId,
  );
  await user.click(screen.getByRole("button", { name: "Reproduce" }));
  await user.click(
    await screen.findByRole("button", { name: "Open as a Task" }),
  );
  assert.ok(await screen.findByRole("alert"));
  assert.equal(calls.closed, 0);
  assert.equal(
    screen.getByRole("button", { name: "Open as a Task" }).disabled,
    false,
  );
  assert.equal(calls.reproduced.length, 1);
});

for (const [state, message] of [
  ["no_token", /METACODES_FEEDBACK_TOKEN/u],
  ["workspace_unavailable", /project folder is not available/u],
  ["token_refused", /did not accept the admin token/u],
  ["not_found", /no report with this number/u],
  ["no_session", /attached no session/u],
  ["invalid", /not a session that can be restored/u],
  ["too_large", /too large to reproduce/u],
  ["unavailable", /could not be reproduced/u],
  [new Error("bridge"), /could not be reproduced/u],
]) {
  test(`a reproduction that ends ${state instanceof Error ? "with a Bridge failure" : `as ${state}`} says why and opens nothing`, async () => {
    const user = userEvent.setup({ document: dom.window.document });
    const calls = show(
      state instanceof Error
        ? state
        : {
            requestId: "1",
            state,
            sessionId: null,
            messageCount: null,
            report: null,
          },
    );
    await user.type(
      screen.getByRole("textbox", { name: "Report number" }),
      reportId,
    );
    await user.click(screen.getByRole("button", { name: "Reproduce" }));
    assert.ok(await screen.findByText(message));
    assert.equal(
      screen.queryByRole("button", { name: "Open as a Task" }),
      null,
    );
    assert.equal(calls.opened.length, 0);
    await user.click(screen.getByRole("button", { name: "Back" }));
    assert.equal(
      screen.getByRole("textbox", { name: "Report number" }).value,
      reportId,
    );
  });
}

test("without a project folder there is nowhere to save a reported session", async () => {
  const user = userEvent.setup({ document: dom.window.document });
  show(imported, { available: [] });
  await user.type(
    screen.getByRole("textbox", { name: "Report number" }),
    reportId,
  );
  assert.ok(screen.getByText(/Add a project folder first/u));
  assert.equal(
    screen.getByRole("button", { name: "Reproduce" }).disabled,
    true,
  );
});
