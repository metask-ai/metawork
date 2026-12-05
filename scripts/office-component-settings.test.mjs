import assert from "node:assert/strict";
import { join } from "node:path";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { componentHost } from "../tests/fixtures/office_component_host.mjs";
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
  HTMLButtonElement: dom.window.HTMLButtonElement,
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

const { cleanup, fireEvent, render, screen, waitFor } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { OfficeComponentSettings } = await vite.ssrLoadModule(
  "/src/features/settings/OfficeComponentSettings.tsx",
);
const { decodeOfficeComponent } = await vite.ssrLoadModule(
  "/src/bridge/office-component.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");
test.after(async () => vite.close());
test.afterEach(() => cleanup());

const initial = {
  phase: "not_installed",
  revision: 1,
  reason: null,
  version: "0.3.2",
  python: "3.13.15",
  bytes: 2048,
  installedBytes: 8192,
  received: 0,
};
test("Settings reads local component state and starts one revision-bound download only on click", async () => {
  let view = initial;
  const calls = [];
  const client = {
    async describeOfficeComponent() {
      return view;
    },
    async changeOfficeComponent(generation, revision, action) {
      calls.push([generation, revision, action]);
      view =
        action === "cancel"
          ? { ...view, phase: "cancelled" }
          : { ...view, phase: "downloading", revision: 2, received: 512 };
      return true;
    },
  };
  const locale = "en-US";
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
      createElement(OfficeComponentSettings, { client, generation: "83" }),
    ),
  );
  const install = await screen.findByRole("button", {
    name: "Download and install",
  });
  assert.match(screen.getByText(/Version 0.3.2/).textContent, /2,048 B/);
  assert.deepEqual(calls, []);
  fireEvent.click(install);
  await screen.findByRole("progressbar", { name: "Downloading" });
  fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
  await waitFor(() =>
    assert.equal(screen.getByRole("status").textContent, "Cancelled"),
  );
  assert.deepEqual(calls, [
    ["83", 1, "install"],
    ["83", 2, "cancel"],
  ]);
});
test("component wire rejects an external URL and an impossible progress count", () => {
  assert.equal(decodeOfficeComponent(initial).bytes, 2048);
  assert.throws(() =>
    decodeOfficeComponent({ ...initial, url: "https://example.invalid" }),
  );
  assert.throws(() => decodeOfficeComponent({ ...initial, received: 2049 }));
});

test(
  "clean Settings installs the published component through the native HTTPS transport",
  {
    skip: !process.env.METAWORK_OFFICE_COMPONENT_TEST_HOST,
  },
  async () => {
    const data = mkdtempSync(join(tmpdir(), "office-settings-"));
    const host = componentHost(
      process.env.METAWORK_OFFICE_COMPONENT_TEST_HOST,
      data,
    );
    let actions = 0;
    let latest;
    const client = {
      async describeOfficeComponent() {
        latest = decodeOfficeComponent(await host.request("snapshot"));
        return latest;
      },
      async changeOfficeComponent(_generation, revision, action) {
        actions++;
        return host.request({ revision, action });
      },
    };
    try {
      const locale = "en-US";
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
          createElement(OfficeComponentSettings, { client, generation: "1" }),
        ),
      );
      const button = await screen.findByRole("button", {
        name: "Download and install",
      });
      assert.equal(latest.phase, "not_installed");
      assert.equal(actions, 0);
      fireEvent.click(button);
      await waitFor(
        () => assert.ok(["ready", "failed"].includes(latest.phase)),
        { timeout: 120000 },
      );
      const published = existsSync(
        join(data, "components", "office-python", "current"),
      );
      assert.equal(actions, 1);
      assert.equal(published, latest.phase === "ready");
      assert.equal(
        latest.phase,
        "ready",
        `${screen.getByRole("status").textContent}; received ${latest.received}/${latest.bytes} B; current=${published}`,
      );
    } finally {
      cleanup();
      try {
        await host.close();
      } finally {
        rmSync(data, { recursive: true, force: true });
      }
    }
  },
);

test(
  "task card needs two distinct user gestures with the managed development component",
  {
    skip:
      !process.env.METAWORK_OFFICE_TASK_TEST_HOST ||
      !process.env.METAWORK_OFFICE_COMPONENT_ARCHIVE,
  },
  async () => {
    const { OfficeTaskCard } = await vite.ssrLoadModule(
      "/src/features/tasks/OfficeTaskCard.tsx",
    );
    const { decodeOfficeTaskCard } = await vite.ssrLoadModule(
      "/src/bridge/office-component.ts",
    );
    const data = mkdtempSync(join(tmpdir(), "office-card-"));
    const host = componentHost(
      process.env.METAWORK_OFFICE_TASK_TEST_HOST,
      data,
      process.env.METAWORK_OFFICE_COMPONENT_ARCHIVE,
    );
    const actions = [];
    const task = 7;
    try {
      const requested = await host.request({ command: "query", task });
      assert.equal(requested.status, "awaiting_confirmation");
      assert.equal(requested.python, undefined);
      const client = {
        async describeOfficeTask(taskId) {
          return decodeOfficeTaskCard(
            await host.request({ command: "card", task: Number(taskId) }),
          );
        },
        async changeOfficeTask(generation, taskId, ticket, revision, action) {
          assert.equal(generation, "9");
          assert.equal(ticket, requested.requestId);
          actions.push(action);
          return host.request({
            command: "act",
            task: Number(taskId),
            ticket,
            revision,
            action,
          });
        },
      };
      const locale = "en-US";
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
          createElement(OfficeTaskCard, {
            client,
            taskId: String(task),
            generation: "9",
            runId: "1",
            running: false,
          }),
        ),
      );
      const install = await screen.findByRole("button", {
        name: "Download and continue",
      });
      assert.equal(await host.request({ command: "calls", task }), 0);
      fireEvent.click(install);
      const resume = await screen.findByRole(
        "button",
        { name: "Continue" },
        { timeout: 120000 },
      );
      assert.equal(await host.request({ command: "calls", task }), 1);
      assert.deepEqual(actions, ["install"]);
      assert.equal(
        (await host.request({ command: "query", task })).status,
        "awaiting_continue",
      );
      fireEvent.click(resume);
      fireEvent.click(resume);
      await waitFor(() =>
        assert.ok(
          !screen.queryByRole("button", { name: "Continue" }),
          "request is consumed",
        ),
      );
      assert.deepEqual(actions, ["install", "continue"]);
      assert.equal(
        (await host.request({ command: "query", task, run: 2 })).status,
        "ready",
      );
    } finally {
      cleanup();
      try {
        await host.close();
      } finally {
        rmSync(data, { recursive: true, force: true });
      }
    }
  },
);
