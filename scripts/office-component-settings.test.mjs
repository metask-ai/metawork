import assert from "node:assert/strict";
import { join } from "node:path";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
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
  "clean Settings installs locked inputs through the native HTTPS transport",
  {
    skip: !process.env.METAWORK_OFFICE_COMPONENT_TEST_HOST,
  },
  async () => {
    const data = mkdtempSync(join(tmpdir(), "office-settings-"));
    let host = componentHost(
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
      const before = await host.request("diagnostics");
      assert.equal(before.mirror + before.upstream, 0);
      fireEvent.click(button);
      await waitFor(
        () => assert.ok(["ready", "failed"].includes(latest.phase)),
        { timeout: 360000 },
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
      const installed = await host.request("diagnostics");
      assert.ok(installed.mirror > 0 && installed.upstream <= installed.mirror);
      if (process.env.METAWORK_OFFICE_REQUIRE_MIRROR === "1")
        assert.equal(installed.upstream, 0);
      const componentRoot = join(data, "components", "office-python");
      const generation = () =>
        readFileSync(join(componentRoot, "current"), "utf8");
      const first = generation();
      const python = join(
        componentRoot,
        first,
        process.platform === "win32"
          ? "python/python.exe"
          : "python/bin/python3.13",
      );
      const smoke = fileURLToPath(
        new URL("./office-component/smoke.py", import.meta.url),
      );
      const result = execFileSync(python, ["-I", "-B", smoke], {
        cwd: data,
        encoding: "utf8",
      });
      console.log({ ...installed, smoke: result.trim() });
      const upgraded = process.env.METAWORK_OFFICE_UPGRADED_TEST_HOST;
      if (upgraded) {
        await host.close();
        host = componentHost(upgraded, data);
        await waitFor(
          async () =>
            assert.equal((await host.request("snapshot")).phase, "ready"),
          { timeout: 60000 },
        );
        const reused = await host.request("diagnostics");
        assert.notEqual(reused.appVersion, installed.appVersion);
        assert.equal(reused.inputDigest, installed.inputDigest);
        assert.equal(generation(), first);
        assert.equal(reused.mirror + reused.upstream, 0);
        console.log({ upgraded: reused });
      }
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

test("Office request recovers from the Product snapshot at Renderer remount", async () => {
  const { OfficeTaskCard } = await vite.ssrLoadModule(
    "/src/features/tasks/OfficeTaskCard.tsx",
  );
  const { decodeWorkbenchSnapshot } = await vite.ssrLoadModule(
    "/src/bridge/decode-contracts.ts",
  );
  // The native pipeline passes two independently captured Product snapshots.
  // Node-only CI uses the same decoder and UI with the canonical wire fixture.
  const [directory, stage] = process.argv.slice(2);
  for (const phase of directory ? [stage] : ["install", "continue"]) {
    const ready = phase === "continue";
    const buttonName = ready ? "Continue" : "Download and continue";
    const actions = [];
    let queries = 0;
    const client = {
      async describeOfficeTask() {
        queries++;
        throw new Error("Unexpected metawork.components.taskCard query");
      },
      async changeOfficeTask(_generation, taskId, requestId, revision, action) {
        actions.push({ taskId, requestId, revision, action });
        return true;
      },
    };
    let requestId;
    for (const file of ["mounted.json", "remounted.json"]) {
      const wire = JSON.parse(
        readFileSync(
          directory
            ? join(directory, file)
            : "frontend/src/bridge/__fixtures__/product-view.fixture",
          "utf8",
        ),
      );
      if (!directory)
        wire.taskPage.officeRequest = {
          requestId: "0123456789abcdef0123456789abcdef",
          canContinue: ready,
          component: { ...initial, phase: ready ? "ready" : "not_installed" },
        };
      const page = decodeWorkbenchSnapshot(wire).taskPage;
      assert.ok(page.officeRequest);
      requestId ??= page.officeRequest.requestId;
      assert.equal(page.officeRequest.requestId, requestId);
      assert.equal(
        page.officeRequest.component.phase,
        ready ? "ready" : "not_installed",
      );
      const ui = render(
        createElement(
          I18nContext.Provider,
          {
            value: {
              locale: "en-US",
              setLocale() {},
              t: (id, values) => translate("en-US", id, values),
            },
          },
          createElement(OfficeTaskCard, {
            client,
            taskId: page.task.id,
            generation: "9",
            card: page.officeRequest,
          }),
        ),
      );
      const button = screen.getByRole("button", { name: buttonName });
      assert.equal(button.disabled, false);
      assert.deepEqual(actions, []);
      if (file === "remounted.json") {
        fireEvent.click(button);
        if (ready) fireEvent.click(button);
        await waitFor(() => assert.equal(actions.length, 1));
        assert.deepEqual(actions[0], {
          taskId: page.task.id,
          requestId,
          revision: page.officeRequest.component.revision,
          action: phase,
        });
      }
      ui.unmount();
    }
    assert.equal(queries, 0);
    if (directory)
      writeFileSync(
        join(directory, "office-action.json"),
        JSON.stringify(actions[0]),
      );
  }
});
