// The notice that damaged configuration files were set aside and started
// again (frontend/src/features/config-recovery/).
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
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  Element: dom.window.Element,
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, render } = await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { ConfigRecoveryNotice, useConfigRecovery } = await vite.ssrLoadModule(
  "/src/features/config-recovery/ConfigRecoveryNotice.tsx",
);
const { decodeRecoveredConfigs, recoveredConfigs } = await vite.ssrLoadModule(
  "/src/contracts/config-recovery.ts",
);
const { I18nProvider } = await vite.ssrLoadModule("/src/i18n/provider.tsx");

test.beforeEach(() => window.localStorage.setItem("metawork.locale", "en-US"));
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

/** A Host that keeps what was not acknowledged, as the set-aside copies do. */
function fakeHost(initial, { recordable = true } = {}) {
  let pending = [...initial];
  const acknowledged = [];
  return {
    acknowledged,
    client: {
      describeConfigRecovery: async () => [...pending],
      acknowledgeConfigRecovery: async (configs) => {
        acknowledged.push(configs);
        if (recordable)
          pending = pending.filter((config) => !configs.includes(config));
        return [...pending];
      },
    },
  };
}

async function mount(client, { root = "D:\\Data\\workspaces" } = {}) {
  function Sidebar({ generation }) {
    const control = useConfigRecovery(client, true, generation);
    return createElement(ConfigRecoveryNotice, {
      control,
      automaticWorkspaceRoot: root,
    });
  }
  const element = (generation) =>
    createElement(I18nProvider, null, createElement(Sidebar, { generation }));
  let view;
  await act(async () => {
    view = render(element("1"));
  });
  return {
    text: () => view.container.textContent,
    lines: () => view.container.querySelectorAll("small").length,
    click: () =>
      act(async () => {
        view.container.querySelector("button").click();
      }),
    reconnect: (generation) =>
      act(async () => {
        view.rerender(element(generation));
      }),
  };
}

test("one notice names every configuration that started again, and one answer ends it", async () => {
  const host = fakeHost(recoveredConfigs);
  const notice = await mount(host.client);
  assert.equal(notice.lines(), recoveredConfigs.length);
  assert.match(
    notice.text(),
    /Scheduled tasks: cleared\. They will not run again/u,
  );
  assert.ok(notice.text().includes("D:\\Data\\workspaces"));
  await notice.click();
  assert.equal(notice.text(), "");
  assert.deepEqual(host.acknowledged, [[...recoveredConfigs]]);
  await notice.reconnect("2");
  assert.equal(notice.text(), "");
});

test("nothing damaged shows nothing", async () => {
  const notice = await mount(fakeHost([]).client);
  assert.equal(notice.text(), "");
});

test("an answer the Host cannot record is asked again on a later connection", async () => {
  const notice = await mount(
    fakeHost(["memory"], { recordable: false }).client,
  );
  await notice.click();
  assert.equal(notice.text(), "");
  await notice.reconnect("2");
  assert.equal(notice.lines(), 1);
});

test("the Host's list is decoded strictly", () => {
  assert.deepEqual(decodeRecoveredConfigs({ configs: ["settings"] }), [
    "settings",
  ]);
  for (const value of [
    { configs: ["history"] },
    { configs: "settings" },
    { configs: [], more: true },
    {},
  ])
    assert.throws(() => decodeRecoveredConfigs(value));
});
