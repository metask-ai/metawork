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
const {
  decodeMemoryListing,
  decodeMemoryNote,
  decodeMemoryUpdateResult,
  decodeMemoryDeleteResult,
} = await vite.ssrLoadModule("/src/contracts/memory.ts");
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

const v1 = "0123456789abcdef";
const v2 = "fedcba9876543210";
const projectKey = "0".repeat(31) + "1";

function listing(overrides = {}) {
  return {
    state: "ready",
    enabled: true,
    settings: "saved",
    limits: { descriptionBytes: 300, textBytes: 8192 },
    scopes: [
      {
        scope: "global",
        projectKey: null,
        projectRemoved: false,
        name: null,
        root: null,
        entries: [
          {
            file: "table-format.md",
            version: v1,
            state: "ready",
            id: "table-format",
            type: "user",
            description: "Spreadsheets as xlsx",
            updated: "2026-12-18T04:00:00Z",
          },
          {
            file: "broken.md",
            version: v2,
            state: "unreadable",
            reason: "invalid_format",
          },
          { file: "tainted.md", version: v2, state: "contains_credential" },
        ],
      },
      {
        scope: "project",
        projectKey,
        projectRemoved: true,
        name: "Annual report",
        root: "C:\\Work\\Report",
        entries: [],
      },
    ],
    ...overrides,
  };
}

const note = {
  outcome: "ready",
  version: v1,
  type: "user",
  description: "Spreadsheets as xlsx",
  text: "The user wants xlsx files.",
  updated: "2026-12-18T04:00:00Z",
};

function host(options = {}) {
  const calls = { reads: 0, views: [], updates: [], deletes: [], switches: [] };
  const read = options.read ?? (() => listing());
  return {
    calls,
    memory: {
      read: async () => {
        calls.reads += 1;
        return decodeMemoryListing(read(calls.reads));
      },
      view: async (scope, file) => {
        calls.views.push({ scope, file });
        return decodeMemoryNote(options.view ?? note);
      },
      update: async (scope, file, expectedVersion, value) => {
        calls.updates.push({ scope, file, expectedVersion, value });
        return decodeMemoryUpdateResult(
          options.update ?? { outcome: "saved", version: v2 },
        );
      },
      delete: async (scope, file, expectedVersion) => {
        calls.deletes.push({ scope, file, expectedVersion });
        return decodeMemoryDeleteResult(
          options.delete ?? { outcome: "deleted" },
        );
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

test("the section lists each scope, and files that are not notes only as such", async () => {
  const client = host();
  section(client);
  await screen.findByText("Spreadsheets as xlsx");
  assert.ok(
    screen.getByRole("checkbox", { name: "Use memory" }).checked === true,
    "memory is shown on",
  );
  await screen.findByText("Global (every task)");
  await screen.findByText("Annual report");
  // The person no longer has this project's entry.
  await screen.findByText("Project removed");
  await screen.findByText("No memories yet.");
  await screen.findByText(
    "The file is not in the memory format. You can only delete it.",
  );
  await screen.findByText(
    "Holds a credential, so it is not shown or used. You can only delete it.",
  );
  // The listing carries no text; nothing was opened yet.
  assert.equal(client.calls.views.length, 0);
  assert.ok(
    screen.queryByText("The user wants xlsx files.") === null,
    "no note text before opening",
  );
});

test("opening a note reads it; an edit is saved over the version it was opened at", async () => {
  const client = host();
  section(client);
  await screen.findByText("Spreadsheets as xlsx");
  fireEvent.click(screen.getAllByRole("button", { name: "Show" })[0]);
  await screen.findByText("The user wants xlsx files.");
  assert.deepEqual(client.calls.views, [
    {
      scope: { scope: "global", projectKey: null },
      file: "table-format.md",
    },
  ]);
  fireEvent.click(screen.getAllByRole("button", { name: "Edit" })[0]);
  const text = screen.getByRole("textbox", { name: "Text" });
  fireEvent.change(text, { target: { value: "xlsx, never csv." } });
  fireEvent.click(screen.getByRole("button", { name: "Save" }));
  await screen.findByText(/^Saved\./u);
  assert.deepEqual(client.calls.updates, [
    {
      scope: { scope: "global", projectKey: null },
      file: "table-format.md",
      expectedVersion: v1,
      value: {
        type: "user",
        description: "Spreadsheets as xlsx",
        text: "xlsx, never csv.",
      },
    },
  ]);
  // The listing is read again after the change.
  await waitFor(() => assert.ok(client.calls.reads >= 2));
});

test("an edit over a changed note is refused and the person can reload", async () => {
  const client = host({ update: { outcome: "conflict", version: v2 } });
  section(client);
  await screen.findByText("Spreadsheets as xlsx");
  fireEvent.click(screen.getAllByRole("button", { name: "Show" })[0]);
  await screen.findByText("The user wants xlsx files.");
  fireEvent.click(screen.getAllByRole("button", { name: "Edit" })[0]);
  fireEvent.change(screen.getByRole("textbox", { name: "Text" }), {
    target: { value: "changed" },
  });
  fireEvent.click(screen.getByRole("button", { name: "Save" }));
  await screen.findByText(/changed after you opened it/u);
  const reads = client.calls.reads;
  fireEvent.click(screen.getByRole("button", { name: "Reload" }));
  await waitFor(() => assert.ok(client.calls.reads > reads));
});

test("an edit over the limit or emptied cannot be saved", async () => {
  const client = host();
  section(client);
  await screen.findByText("Spreadsheets as xlsx");
  fireEvent.click(screen.getAllByRole("button", { name: "Show" })[0]);
  await screen.findByText("The user wants xlsx files.");
  fireEvent.click(screen.getAllByRole("button", { name: "Edit" })[0]);
  const text = screen.getByRole("textbox", { name: "Text" });
  fireEvent.change(text, { target: { value: "x".repeat(8193) } });
  assert.ok(
    screen.getByRole("button", { name: "Save" }).disabled === true,
    "over the byte limit",
  );
  fireEvent.change(text, { target: { value: "  " } });
  assert.ok(
    screen.getByRole("button", { name: "Save" }).disabled === true,
    "empty text",
  );
  fireEvent.change(text, { target: { value: "ok" } });
  fireEvent.change(screen.getByRole("textbox", { name: "Summary" }), {
    target: { value: "" },
  });
  assert.ok(
    screen.getByRole("button", { name: "Save" }).disabled === true,
    "an empty summary",
  );
  assert.equal(client.calls.updates.length, 0);
});

test("deleting asks first and names the version the list showed", async () => {
  const client = host();
  section(client);
  await screen.findByText("Spreadsheets as xlsx");
  // The unreadable file can be deleted too; delete the note.
  fireEvent.click(screen.getAllByRole("button", { name: "Delete" })[0]);
  await screen.findByText(/^Delete this memory\?/u);
  assert.equal(client.calls.deletes.length, 0);
  const confirm = screen
    .getAllByRole("button", { name: "Delete" })
    .find((button) => button.closest("[role=alert]") !== null);
  fireEvent.click(confirm);
  await waitFor(() => assert.equal(client.calls.deletes.length, 1));
  assert.deepEqual(client.calls.deletes[0], {
    scope: { scope: "global", projectKey: null },
    file: "table-format.md",
    expectedVersion: v1,
  });
});

test("the switch saves the person's choice; an unreadable setting says the default applies", async () => {
  const client = host({ read: () => listing({ settings: "unreadable" }) });
  section(client);
  await screen.findByText(/could not be read, so memory is on/u);
  fireEvent.click(screen.getByRole("checkbox", { name: "Use memory" }));
  await waitFor(() => assert.deepEqual(client.calls.switches, [false]));
  cleanup();

  const failing = host({ switch: "failed" });
  section(failing);
  await screen.findByText("Spreadsheets as xlsx");
  fireEvent.click(screen.getByRole("checkbox", { name: "Use memory" }));
  await screen.findByText("The setting could not be saved. Try again.");
});

test("an unavailable store says so and lists nothing", async () => {
  const client = host({ read: () => ({ state: "unavailable" }) });
  section(client, "zh-CN");
  await screen.findByText(/^记忆不可用/u);
  assert.ok(
    screen.queryByRole("checkbox") === null,
    "no switch without a store",
  );
});

test("the decoders refuse replies that break the contract", () => {
  assert.throws(() =>
    decodeMemoryListing({ ...listing(), scopes: listing().scopes.slice(1) }),
  );
  assert.throws(() =>
    decodeMemoryListing({
      ...listing(),
      scopes: [
        {
          ...listing().scopes[0],
          entries: [
            { file: "a.md", version: "short", state: "contains_credential" },
          ],
        },
      ],
    }),
  );
  assert.throws(() =>
    decodeMemoryListing({
      ...listing(),
      scopes: [
        { ...listing().scopes[0], projectRemoved: true },
        listing().scopes[1],
      ],
    }),
  );
  assert.throws(() => decodeMemoryNote({ outcome: "ready", version: v1 }));
  assert.throws(() =>
    decodeMemoryUpdateResult({ outcome: "saved", version: v1, extra: 1 }),
  );
  assert.throws(() => decodeMemoryDeleteResult({ outcome: "conflict" }));
});
