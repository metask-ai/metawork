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
  HTMLElement: dom.window.HTMLElement,
  MutationObserver: dom.window.MutationObserver,
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, render, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { useHostSettings } = await vite.ssrLoadModule(
  "/src/app/host-settings.ts",
);
const { I18nProvider } = await vite.ssrLoadModule("/src/i18n/provider.tsx");
const { useI18n } = await vite.ssrLoadModule("/src/i18n/context.ts");

const legacy = {
  locale: "metawork.locale",
  automatic: "metawork.feedback.automatic-error-reports",
  modelSetup: "metawork.model-setup-handled",
};

test.beforeEach(() => window.localStorage.clear());
test.afterEach(() => cleanup());
test.after(async () => {
  await vite.close();
  dom.window.close();
});

/** A Host that keeps settings the way src/app/settings.zig does. */
function fakeHost(initial = {}, { acceptImport = true } = {}) {
  const settings = {
    displayLanguage: null,
    automaticErrorReports: true,
    modelSetupIntroduced: false,
    available: true,
    ...initial,
  };
  const calls = { imports: [], updates: [], describes: 0 };
  const client = {
    describeSettings: async () => {
      calls.describes++;
      return { ...settings };
    },
    updateSettings: async (change) => {
      calls.updates.push(change);
      Object.assign(settings, change);
      return { accepted: true, settings: { ...settings } };
    },
    importLegacySettings: async (values) => {
      calls.imports.push(values);
      if (!acceptImport) return { accepted: false, settings: { ...settings } };
      return { accepted: true, settings: { ...settings } };
    },
  };
  return { client, settings, calls };
}

function mount(client, generation = "1") {
  const seen = {};
  function Probe({ generation }) {
    const control = useHostSettings(client, true, generation);
    const i18n = useI18n();
    Object.assign(seen, {
      control,
      locale: i18n.locale,
      setLocale: i18n.setLocale,
    });
    return null;
  }
  const view = render(
    createElement(I18nProvider, null, createElement(Probe, { generation })),
  );
  return {
    seen,
    reconnect: (next) =>
      view.rerender(
        createElement(
          I18nProvider,
          null,
          createElement(Probe, { generation: next }),
        ),
      ),
  };
}

test("old localStorage values reach the Host once and are then removed", async () => {
  window.localStorage.setItem(legacy.locale, "zh-CN");
  window.localStorage.setItem(legacy.automatic, "false");
  window.localStorage.setItem(legacy.modelSetup, "true");
  const host = fakeHost();
  const app = mount(host.client);
  await waitFor(() => assert.ok(app.seen.control.settings));
  assert.deepEqual(host.calls.imports, [
    {
      displayLanguage: "zh-CN",
      automaticErrorReports: false,
      modelSetupIntroduced: true,
    },
  ]);
  for (const key of Object.values(legacy))
    assert.equal(window.localStorage.getItem(key), null, key);
  // The import comes before the read, so the first read is the Host's.
  assert.ok(host.calls.describes >= 1);
  app.reconnect("2");
  await waitFor(() => assert.ok(host.calls.describes >= 2));
  assert.equal(host.calls.imports.length, 1);
});

test("old values the Host did not record are offered again; unusable ones are dropped", async () => {
  window.localStorage.setItem(legacy.automatic, "false");
  const refused = fakeHost({}, { acceptImport: false });
  mount(refused.client);
  await waitFor(() => assert.equal(refused.calls.describes, 1));
  assert.equal(refused.calls.imports.length, 1);
  assert.equal(window.localStorage.getItem(legacy.automatic), "false");
  cleanup();

  window.localStorage.clear();
  window.localStorage.setItem(legacy.locale, "fr-FR");
  window.localStorage.setItem(legacy.modelSetup, "no");
  const host = fakeHost();
  mount(host.client);
  await waitFor(() => assert.equal(host.calls.describes, 1));
  assert.deepEqual(host.calls.imports, []);
  assert.equal(window.localStorage.getItem(legacy.locale), null);
  assert.equal(window.localStorage.getItem(legacy.modelSetup), null);
});

test("the Host's language replaces the one shown and a language the user picks is recorded there", async () => {
  const host = fakeHost({ displayLanguage: "zh-CN" });
  const app = mount(host.client);
  await waitFor(() => assert.equal(app.seen.locale, "zh-CN"));
  // Adopting the Host's own value writes nothing back.
  assert.deepEqual(host.calls.updates, []);
  // Only a first-paint hint stays in the WebView.
  assert.equal(window.localStorage.getItem("metawork.locale-hint"), "zh-CN");
  await act(async () => app.seen.setLocale("en-US"));
  await waitFor(() =>
    assert.deepEqual(host.calls.updates, [{ displayLanguage: "en-US" }]),
  );
  assert.equal(host.settings.displayLanguage, "en-US");
  assert.equal(window.localStorage.getItem(legacy.locale), null);
});

test("a language picked before the Host answers is not written over the Host's value", async () => {
  let answer;
  const host = fakeHost({ displayLanguage: "zh-CN" });
  const describe = host.client.describeSettings;
  host.client.describeSettings = () =>
    new Promise((resolve) => {
      answer = () => resolve(describe());
    });
  const app = mount(host.client);
  await waitFor(() => assert.ok(answer));
  await act(async () => app.seen.setLocale("en-US"));
  assert.deepEqual(host.calls.updates, []);
  await act(async () => answer());
  await waitFor(() => assert.equal(app.seen.locale, "zh-CN"));
  assert.deepEqual(host.calls.updates, []);
});
