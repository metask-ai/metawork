import assert from "node:assert/strict";
import { join } from "node:path";
import test, { mock } from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  HTMLButtonElement: dom.window.HTMLButtonElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  HTMLSelectElement: dom.window.HTMLSelectElement,
  HTMLTextAreaElement: dom.window.HTMLTextAreaElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { Memory } = await vite.ssrLoadModule("/src/features/memory/Memory.tsx");
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { decodeMemorySwitch } = await vite.ssrLoadModule(
  "/src/contracts/memory.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.after(async () => vite.close());
test.afterEach(() => cleanup());

// The section runs under a HostProvider whose connection never talks to a
// Host; each session begins ready in generation "1", security epoch "1".
const connections = [];
mock.method(AppConnection.prototype, "start", function () {
  connections.push(this);
  return Promise.resolve();
});
mock.method(AppConnection.prototype, "stop", async () => {});

// The Host's memory requests are the switch alone: no note is read here.
function host(options = {}) {
  const calls = { reads: 0, switches: [] };
  const read = options.read ?? (() => ({ state: "ready", enabled: true }));
  return {
    calls,
    memory: {
      read: async () => {
        calls.reads += 1;
        return decodeMemorySwitch(read(calls.reads));
      },
      setEnabled: async (enabled) => {
        calls.switches.push(enabled);
        return { outcome: options.switch ?? "saved" };
      },
    },
  };
}

function section(client, locale = "en-US") {
  render(
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale,
          setLocale() {},
          t: (id, values) => translate(locale, id, values),
        },
      },
      createElement(HostProvider, { client }, createElement(Memory)),
    ),
  );
  const { callbacks } = connections.at(-1);
  act(() => {
    callbacks.onGeneration("1");
    callbacks.onSecurityInvalidated("1", "1");
    callbacks.onReady(true);
  });
}

test("the section is the switch and what it means, and lists no note", async () => {
  section(host(), "zh-CN");
  const toggle = await screen.findByRole("checkbox", { name: "使用记忆" });
  assert.equal(toggle.checked, true);
  await screen.findByText(
    /^记忆保存在这台电脑的 MetaWork 里，不跟 Metask 账号走/u,
  );
  await screen.findByText(/记忆会随任务发给所用的模型/u);
  await screen.findByText(
    "想查看、修改或删除记忆，直接在任务里告诉 MetaWork。",
  );
  // Nothing to open, edit or delete: the switch is the only control.
  assert.deepEqual(
    screen.queryAllByRole("button").map((button) => button.textContent),
    [],
  );
  assert.equal(screen.getAllByRole("checkbox").length, 1);
});

test("the switch saves the person's choice and reads it again", async () => {
  const client = host({
    read: (reads) => ({ state: "ready", enabled: reads === 1 }),
  });
  section(client);
  const toggle = await screen.findByRole("checkbox", { name: "Use memory" });
  assert.equal(toggle.checked, true);
  fireEvent.click(toggle);
  await waitFor(() => assert.deepEqual(client.calls.switches, [false]));
  await waitFor(() =>
    assert.equal(
      screen.getByRole("checkbox", { name: "Use memory" }).checked,
      false,
    ),
  );
  assert.ok(client.calls.reads >= 2, "the switch is read again");
  cleanup();

  const failing = host({ switch: "failed" });
  section(failing);
  fireEvent.click(await screen.findByRole("checkbox", { name: "Use memory" }));
  await screen.findByText("The setting could not be saved. Try again.");
  cleanup();

  section(host({ switch: "unavailable" }));
  fireEvent.click(await screen.findByRole("checkbox", { name: "Use memory" }));
  await screen.findByText(/^The saved memory switch cannot be read right now/u);
});

test("an unavailable store says so and shows no switch", async () => {
  const client = host({ read: () => ({ state: "unavailable" }) });
  section(client, "zh-CN");
  await screen.findByText(/^记忆不可用/u);
  assert.ok(
    screen.queryByRole("checkbox") === null,
    "no switch without a store",
  );
});

test("the decoder takes the switch and nothing else", () => {
  assert.deepEqual(decodeMemorySwitch({ state: "ready", enabled: false }), {
    state: "ready",
    enabled: false,
  });
  assert.deepEqual(decodeMemorySwitch({ state: "unavailable" }), {
    state: "unavailable",
  });
  assert.throws(() => decodeMemorySwitch({ state: "ready" }));
  assert.throws(() =>
    decodeMemorySwitch({ state: "ready", enabled: true, scopes: [] }),
  );
  assert.throws(() =>
    decodeMemorySwitch({ state: "ready", enabled: true, settings: "saved" }),
  );
  assert.throws(() =>
    decodeMemorySwitch({ state: "unavailable", enabled: false }),
  );
  assert.throws(() => decodeMemorySwitch({ state: "ready", enabled: "yes" }));
});
