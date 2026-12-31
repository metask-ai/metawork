import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test, { mock } from "node:test";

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

const { act, cleanup, render, screen, fireEvent, within } =
  await import("./renderer-testing-library.mjs");
globalThis.ResizeObserver = class {
  observe() {}
  disconnect() {}
};
dom.window.matchMedia = (media) => ({
  media,
  matches: false,
  addEventListener() {},
  removeEventListener() {},
});
if (!HTMLElement.prototype.scrollIntoView)
  HTMLElement.prototype.scrollIntoView = () => {};

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const { Knowledge } = await vite.ssrLoadModule(
  "/src/features/knowledge/Knowledge.tsx",
);
const { BridgeClient } = await vite.ssrLoadModule("/src/services/client.ts");
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);

// The page runs under a HostProvider whose connection never talks to a Host.
const connections = [];
mock.method(AppConnection.prototype, "start", function () {
  connections.push(this);
  return Promise.resolve();
});
mock.method(AppConnection.prototype, "stop", async () => {});

// What src/product/knowledge.zig writes, by its own test.
const [spaces, measures, files] = readFileSync(
  new URL("../src/product/knowledge/answers.fixture", import.meta.url),
  "utf8",
)
  .trim()
  .split(/\r?\n/)
  .map((line) => JSON.parse(line));
const whole = {
  "metawork.knowledge.listSpaces": spaces,
  "metawork.knowledge.readMeasures": measures,
  "metawork.knowledge.listFiles": files,
  "metawork.knowledge.start": { outcome: "started" },
};

/** The page of account 7 over a Host that answers `answers` by command. */
function page(answers, account = { state: "authenticated", accountId: "7" }) {
  const asked = [];
  const onLogin = mock.fn();
  const client = new BridgeClient({
    bridge: {
      invoke: async (command, payload) => {
        asked.push([command.split(".").at(-1), payload]);
        const answer = answers[command];
        return "outcome" in answer
          ? answer
          : { ...answer, requestId: payload.requestId };
      },
    },
  });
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
      createElement(
        HostProvider,
        { client },
        createElement(Knowledge, { account, onLogin }),
      ),
    ),
  );
  const { callbacks } = connections.at(-1);
  act(() => {
    callbacks.onGeneration("1");
    callbacks.onSecurityInvalidated("1", "1");
    callbacks.onReady(true);
  });
  return { asked, onLogin, names: () => asked.map(([name]) => name) };
}
const refused = (state) => ({ requestId: "1", state });

test("The page shows the Host's spaces, their figures and the opened space's files", async () => {
  const { asked } = page(whole);
  const card = await screen.findByRole("article", { name: "Research" });
  assert.ok(within(card).getByText("Organizing"));
  assert.ok(within(card).getByText("3 materials"));
  assert.ok(await screen.findByText("2.0 KB"));
  assert.equal(screen.queryByRole("article", { name: "Handbook" }), null);
  fireEvent.click(screen.getByRole("button", { name: "Open Research" }));
  fireEvent.click(
    await screen.findByRole("button", { name: "View file a/one.pdf" }),
  );
  assert.ok(screen.getByText("First"));
  assert.equal(screen.getAllByText("2.0 KB").length, 1);
  assert.deepEqual(asked.at(-1), [
    "listFiles",
    { generation: "1", requestId: "3", spaceId: spaces.spaces[0].id },
  ]);
});

test("Figures the service does not give leave the list and the files alone", async () => {
  page({
    ...whole,
    "metawork.knowledge.readMeasures": refused("unavailable"),
  });
  await screen.findByRole("article", { name: "Research" });
  assert.equal(screen.getAllByText("—").length, 2);
  fireEvent.click(screen.getByRole("button", { name: "Open Research" }));
  assert.ok(await screen.findByRole("button", { name: "View file two.md" }));
});

test("Nothing is asked without an account, and a first use waits for the user", async () => {
  const signedOut = page(whole, { state: "signed_out", accountId: "" });
  fireEvent.click(screen.getByRole("button", { name: "Sign in with Metask" }));
  assert.equal(signedOut.onLogin.mock.callCount(), 1);
  assert.deepEqual(signedOut.asked, []);
  cleanup();

  const answers = {
    ...whole,
    "metawork.knowledge.listSpaces": refused("not_started"),
  };
  const first = page(answers);
  const start = await screen.findByRole("button", { name: "Get started" });
  assert.deepEqual(first.names(), ["listSpaces"]);
  answers["metawork.knowledge.listSpaces"] = spaces;
  fireEvent.click(start);
  await screen.findByRole("article", { name: "Research" });
  assert.deepEqual(first.asked[1], ["start", { accountId: "7" }]);
});

test("A service out of reach is said once, and trying again asks past its memory", async () => {
  const answers = {
    ...whole,
    "metawork.knowledge.listSpaces": refused("unavailable"),
  };
  const { asked } = page(answers);
  const retry = await screen.findByRole("button", { name: "Try again" });
  assert.equal(screen.getAllByText("—").length, 3);
  answers["metawork.knowledge.listSpaces"] = spaces;
  fireEvent.click(retry);
  await screen.findByRole("article", { name: "Research" });
  assert.deepEqual(
    asked
      .filter(([name]) => name === "listSpaces")
      .map(([, payload]) => payload.fresh),
    [false, true],
  );
});
