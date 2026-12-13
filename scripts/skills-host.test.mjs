import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement, useState } from "react";
import { createServer } from "vite";

import { initialViewScope } from "../frontend/src/contracts/contracts.ts";
import { productStateFixture } from "./test-support/product-view-fixture.mjs";

// The Skills page as the app mounts it (SkillsManagement, with the catalog
// refresh the app holds): its Host reads run through useHostRead and its
// commands through useHostCommand, in the generation that sent them. The
// page's own behavior is covered by skills-center and
// skill-import-interaction.

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
for (const name of [
  "window",
  "document",
  "Node",
  "NodeFilter",
  "DocumentFragment",
  "Element",
  "Event",
  "FocusEvent",
  "KeyboardEvent",
  "MouseEvent",
  "HTMLElement",
  "HTMLButtonElement",
  "HTMLInputElement",
  "MutationObserver",
  "CustomEvent",
  "PointerEvent",
])
  globalThis[name] = name === "window" ? dom.window : dom.window[name];
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});
globalThis.getComputedStyle = dom.window.getComputedStyle.bind(dom.window);
globalThis.requestAnimationFrame = dom.window.requestAnimationFrame.bind(
  dom.window,
);
globalThis.cancelAnimationFrame = dom.window.cancelAnimationFrame.bind(
  dom.window,
);
globalThis.ResizeObserver = class {
  observe() {}
  unobserve() {}
  disconnect() {}
};
globalThis.CSS = { escape: (value) => value.replace(/["\\]/g, "\\$&") };
window.matchMedia = (query) => ({
  matches: false,
  media: query,
  addEventListener() {},
  removeEventListener() {},
});
for (const name of [
  "scrollIntoView",
  "setPointerCapture",
  "releasePointerCapture",
])
  HTMLElement.prototype[name] ??= () => {};
HTMLElement.prototype.hasPointerCapture ??= () => false;
HTMLButtonElement.prototype.getBoundingClientRect = () => ({
  x: 16,
  y: 16,
  width: 320,
  height: 36,
  top: 16,
  right: 336,
  bottom: 52,
  left: 16,
  toJSON() {
    return this;
  },
});
const { act, cleanup, fireEvent, render, screen, waitFor, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { SkillsManagement } = await vite.ssrLoadModule(
  "/src/features/skills/SkillsManagement.tsx",
);
const { SkillsPage } = await vite.ssrLoadModule(
  "/src/features/skills/SkillsPage.tsx",
);
const { useSkillCatalogRefresh, useSkillManagementCommands } =
  await vite.ssrLoadModule("/src/features/skills/hooks.ts");
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { snapshotWriter } = await vite.ssrLoadModule(
  "/src/stores/snapshot-writer.ts",
);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

test.afterEach(() => {
  cleanup();
  snapshotWriter.clear();
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

const fixture = (name) =>
  JSON.parse(
    readFileSync(
      new URL(
        `../frontend/src/contracts/__fixtures__/${name}.fixture`,
        import.meta.url,
      ),
      "utf8",
    ),
  );

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

/** A personal Skill the page can retry, uninstall and switch off. */
const review = {
  ...fixture("skill-recovery-required"),
  managementState: "ready",
  skillId: "review",
  skillPolicyKey: "review",
  canUninstall: true,
  canRetry: true,
  enabled: true,
  enablementState: "enabled",
  canSetEnabled: true,
  selectionRevision: "1",
};

/** The snapshot the connection reads for the Skills page. */
function skillsSnapshot() {
  const state = fixture("app-snapshot");
  state.skillManagement.availability = "ready";
  state.skillManagement.enablementAvailability = "ready";
  state.capabilities.managementSkillVersion = "1";
  return productStateFixture(state, {
    ...initialViewScope,
    management: "skills",
  });
}

/** What the Host answers the management reader: the personal scope. */
function managementScope(snapshot, assets = [review]) {
  return {
    available: true,
    catalog: {
      availability: "ready",
      revision: "personal",
      selectionRevision: "1",
      redacted: false,
      issues: [],
      skills: [],
    },
    sourceDiscovery: null,
    management: { ...snapshot.skillManagement, assets },
  };
}

const requestNames = [
  "refreshSkillCatalog",
  "setSkillEnabled",
  "chooseSkillImport",
  "prepareSkillImport",
  "installSkill",
  "reimportSkill",
  "uninstallSkill",
  "uninstallExternalSkill",
  "retrySkillVerification",
  "exportSkill",
  "skillDetail",
];

/**
 * `view` under a HostProvider whose AppConnection never talks to a Host:
 * the test raises its callbacks. The session starts ready in generation
 * "1", security epoch "1"; `refreshes` holds each wait for a committed
 * view, which the test ends; `reads` records the Skill scope reads, and
 * `sent` every other request.
 */
async function renderHosted(ctx, view, snapshot, replies = {}) {
  const connections = [];
  ctx.mock.method(AppConnection.prototype, "start", function () {
    connections.push(this);
    return Promise.resolve();
  });
  ctx.mock.method(AppConnection.prototype, "stop", async () => {});
  const refreshes = [];
  ctx.mock.method(AppConnection.prototype, "refresh", () => {
    const gate = deferred();
    refreshes.push(gate);
    return gate.promise;
  });
  const reads = [];
  const sent = [];
  const client = {
    readSkillScope: async (...values) => {
      reads.push(values);
      return values[3] ? managementScope(snapshot) : null;
    },
    ...Object.fromEntries(
      requestNames.map((name) => [
        name,
        (...values) => {
          sent.push([name, ...values]);
          return (
            replies[name]?.(...values) ??
            Promise.resolve(
              name === "skillDetail" ? { available: false } : undefined,
            )
          );
        },
      ]),
    ),
  };
  snapshotWriter.accept(snapshot);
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
      createElement(HostProvider, { client }, view),
    ),
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return { raise, refreshes, reads, sent };
}

let showPage = () => {};
/**
 * The app's part: the catalog refresh it holds across pages, and the page
 * it mounts while the Skills page is the one shown.
 */
function Skills() {
  const [shown, setShown] = useState(true);
  showPage = setShown;
  const catalogRefresh = useSkillCatalogRefresh();
  return shown
    ? createElement(SkillsManagement, {
        pluginNavigation: createElement("nav", { "aria-label": "Plugins" }),
        loading: createElement("p", null, "Loading the plugins"),
        query: "",
        onQuery() {},
        covered: false,
        catalogRefresh,
        onUseSkill: () => "opened",
      })
    : createElement("p", null, "Another page");
}

async function renderSkills(ctx, replies) {
  const snapshot = skillsSnapshot();
  const hosted = await renderHosted(
    ctx,
    createElement(Skills),
    snapshot,
    replies,
  );
  await screen.findByRole("button", { name: /review/ });
  return hosted;
}

const shown = (text) => document.body.textContent.includes(text);
const locked = (element) =>
  element.hasAttribute("data-disabled") ||
  element.getAttribute("aria-disabled") === "true";
const mutationFailed = "The Skill change could not be completed.";
const refreshFailed = "The Skill catalog could not be refreshed.";
const enablementFailed =
  "Could not change whether “review” is enabled. Refresh and try again.";
const refreshButton = () =>
  screen.getByRole("button", { name: /^Refresh|^Refreshing/ });

/**
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, the whole document and React's fibers
 * included, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}

async function openReview() {
  fireEvent.click(screen.getByRole("button", { name: /review/ }));
  return within(await screen.findByRole("dialog", { name: "review" }));
}

test("the page reads its management scope in the session's fence and shows it", async (ctx) => {
  const { reads } = await renderSkills(ctx);
  assert.deepEqual(reads, [["1", "1", "management", { kind: "personal" }]]);
  assert.ok(screen.getByRole("switch", { name: "Toggle review" }));
});

test("a retry waits for the committed view in its generation, then the page goes on", async (ctx) => {
  const { refreshes, sent } = await renderSkills(ctx, {
    retrySkillVerification: async (installId) => ({
      accepted: true,
      installId,
      verificationPending: true,
      reason: null,
    }),
  });
  const dialog = await openReview();
  fireEvent.click(dialog.getByRole("button", { name: "Retry" }));
  assert.deepEqual(sent.at(-1), ["retrySkillVerification", review.installId]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(dialog.getByRole("button", { name: "Retry" }).disabled, true);
  await act(async () => refreshes[0].resolve());
  assert.equal(dialog.getByRole("button", { name: "Retry" }).disabled, false);
});

test("a failed retry waits for the committed view too, then shows the failure", async (ctx) => {
  const { refreshes } = await renderSkills(ctx, {
    retrySkillVerification: async () => {
      throw new Error("rejected");
    },
  });
  const dialog = await openReview();
  fireEvent.click(dialog.getByRole("button", { name: "Retry" }));
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(shown(mutationFailed), false);
  await act(async () => refreshes[0].resolve());
  assert.equal(shown(mutationFailed), true);
});

test("enabling waits for the committed view after a result, not after a failure", async (ctx) => {
  const replies = [
    async () => ({ applied: true, selectionRevision: "2", reason: null }),
    async () => {
      throw new Error("rejected");
    },
  ];
  const { refreshes, sent } = await renderSkills(ctx, {
    setSkillEnabled: () => replies.shift()(),
  });
  const toggle = () => screen.getByRole("switch", { name: "Toggle review" });
  fireEvent.click(toggle());
  assert.deepEqual(sent.at(-1), [
    "setSkillEnabled",
    { scope: "personal" },
    "review",
    "disabled",
    "personal",
    "1",
  ]);
  await waitFor(() => assert.equal(refreshes.length, 1));
  await act(async () => refreshes[0].resolve());
  await waitFor(() => assert.equal(locked(toggle()), false));
  fireEvent.click(toggle());
  await waitFor(() => assert.equal(shown(enablementFailed), true));
  assert.equal(refreshes.length, 1);
});

test("the catalog refresh reads the committed view after any result, and says when the Host did not take it", async (ctx) => {
  const { refreshes, sent } = await renderSkills(ctx, {
    refreshSkillCatalog: async () => ({
      accepted: false,
      reason: "catalog_unavailable",
    }),
  });
  fireEvent.click(refreshButton());
  assert.deepEqual(sent.at(-1), ["refreshSkillCatalog"]);
  assert.equal(refreshButton().disabled, true);
  await waitFor(() => assert.equal(refreshes.length, 1));
  assert.equal(shown(refreshFailed), false);
  await act(async () => refreshes[0].resolve());
  assert.equal(shown(refreshFailed), true);
  assert.equal(refreshButton().disabled, false);
});

test("choosing an import reads no committed view", async (ctx) => {
  const { refreshes, sent } = await renderSkills(ctx, {
    chooseSkillImport: async () => ({ status: "cancelled" }),
  });
  await chooseFolder();
  await waitFor(() =>
    assert.deepEqual(sent.at(-1), [
      "chooseSkillImport",
      "directory",
      { kind: "personal" },
    ]),
  );
  await act(async () => undefined);
  assert.equal(refreshes.length, 0);
});

test("the catalog refresh outlives the page: back on it, it still runs, one at a time", async (ctx) => {
  const reply = deferred();
  const { refreshes, sent } = await renderSkills(ctx, {
    refreshSkillCatalog: () => reply.promise,
  });
  fireEvent.click(refreshButton());
  await act(async () => showPage(false));
  await act(async () => showPage(true));
  await screen.findByRole("button", { name: /review/ });
  assert.equal(refreshButton().disabled, true);
  fireEvent.click(refreshButton());
  assert.equal(
    sent.filter(([name]) => name === "refreshSkillCatalog").length,
    1,
  );
  await act(async () => reply.reject(new Error("rejected")));
  await waitFor(() => assert.equal(refreshes.length, 1));
  await act(async () => refreshes[0].resolve());
  // Its failure stays across pages too.
  await act(async () => showPage(false));
  await act(async () => showPage(true));
  await screen.findByRole("button", { name: /review/ });
  assert.equal(shown(refreshFailed), true);
});

// Plan §5.2, D9: these results reached the page before the migration.

test("a result that arrives in a newer generation is dropped: no refresh, nothing in flight", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderSkills(ctx, {
    retrySkillVerification: () => reply.promise,
  });
  let dialog = await openReview();
  fireEvent.click(dialog.getByRole("button", { name: "Retry" }));
  await raise("onGeneration", "2");
  await screen.findByRole("button", { name: /review/ });
  dialog = await openReview();
  // The new generation's page has nothing in flight.
  assert.equal(dialog.getByRole("button", { name: "Retry" }).disabled, false);
  await act(async () =>
    reply.resolve({
      accepted: false,
      installId: review.installId,
      verificationPending: false,
      reason: "local_storage_failed",
    }),
  );
  assert.equal(refreshes.length, 0);
  assert.equal(shown(mutationFailed), false);
});

test("a failure that arrives in a newer generation shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderSkills(ctx, {
    retrySkillVerification: () => reply.promise,
  });
  const dialog = await openReview();
  fireEvent.click(dialog.getByRole("button", { name: "Retry" }));
  await raise("onGeneration", "2");
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(refreshes.length, 0);
  assert.equal(shown(mutationFailed), false);
});

/** A prepared personal import of a new Skill. */
const prepared = {
  status: "prepared",
  previewId: "7",
  operationId: "5",
  preparationRevision: "2",
  sourceKind: "local_directory",
  effect: "create",
  installId: null,
  scope: { kind: "personal", workspaceId: null, workspaceEpoch: null },
  invocationName: "demo",
  displayName: "Demo Skill",
  description: "Check resources.",
  definition: "---\nname: demo\n---\nRead note.txt.",
  fileCount: 2,
  totalBytes: 42,
  blocker: null,
};

async function chooseFolder() {
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Add", exact: true }));
  await user.click(
    await screen.findByRole("menuitem", { name: "Choose folder" }),
  );
}

test("a new generation shows a page of its own: an open import closes and its preview is released", async (ctx) => {
  const { raise, sent } = await renderSkills(ctx, {
    chooseSkillImport: async () => prepared,
    prepareSkillImport: async () => ({ status: "cancelled" }),
  });
  await chooseFolder();
  await screen.findByRole("button", { name: "Install Skill" });
  await raise("onGeneration", "2");
  assertNotShown(screen.queryByRole("dialog"), "the import");
  assert.deepEqual(sent.at(-1), ["prepareSkillImport", "7", "2", null]);
});

test("a catalog refresh that ends in a newer generation reads no committed view and shows nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderSkills(ctx, {
    refreshSkillCatalog: () => reply.promise,
  });
  fireEvent.click(refreshButton());
  await raise("onGeneration", "2");
  await screen.findByRole("button", { name: /review/ });
  // The new generation can refresh at once.
  assert.equal(refreshButton().disabled, false);
  await act(async () => reply.reject(new Error("rejected late")));
  assert.equal(refreshes.length, 0);
  assert.equal(shown(refreshFailed), false);
});

test("a catalog refresh failure belongs to its generation", async (ctx) => {
  const { raise, refreshes } = await renderSkills(ctx, {
    refreshSkillCatalog: async () => {
      throw new Error("rejected");
    },
  });
  fireEvent.click(refreshButton());
  await waitFor(() => assert.equal(refreshes.length, 1));
  await act(async () => refreshes[0].resolve());
  assert.equal(shown(refreshFailed), true);
  await raise("onGeneration", "2");
  await screen.findByRole("button", { name: /review/ });
  assert.equal(shown(refreshFailed), false);
});

test("an import the Host prepared for an older generation is released, not shown", async (ctx) => {
  const reply = deferred();
  const { raise, sent } = await renderSkills(ctx, {
    chooseSkillImport: () => reply.promise,
  });
  await chooseFolder();
  await waitFor(() => assert.equal(sent.at(-1)?.[0], "chooseSkillImport"));
  await raise("onGeneration", "2");
  await act(async () => reply.resolve(prepared));
  assert.deepEqual(sent.at(-1), ["prepareSkillImport", "7", "2", null]);
  assertNotShown(screen.queryByRole("dialog"), "the import");
});

// Without the generation key: the page that sent a command stays mounted
// in the new generation, and its own cleanup must end what it holds in
// flight once the old result arrives (plan §10.10, the stale rejection).

/**
 * The page with the feature's commands, as one generation's page. Its
 * Skills stay put across the generation change, as a read reset would
 * otherwise close what it has open.
 */
function UnkeyedSkillsPage({ snapshot }) {
  const commands = useSkillManagementCommands();
  const catalogRefresh = useSkillCatalogRefresh();
  const scope = managementScope(snapshot);
  return createElement(SkillsPage, {
    pluginNavigation: createElement("nav", { "aria-label": "Plugins" }),
    management: scope.management,
    sourceDiscovery: null,
    catalog: scope.catalog,
    query: "",
    refreshRequest: catalogRefresh.request,
    disabled: false,
    onQuery() {},
    onRefresh: () => void catalogRefresh.refresh(),
    onSetEnabled: commands.setEnabled,
    onUseSkill: () => "opened",
    onChooseImport: commands.chooseImport,
    onDiscardImport: commands.discardImport,
    onInstall: commands.install,
    onReimport: commands.reimport,
    onUninstall: commands.uninstall,
    onRetry: commands.retry,
    onExport: commands.exportSkill,
    onDetail: commands.detail,
  });
}

async function renderUnkeyed(ctx, replies) {
  const snapshot = skillsSnapshot();
  const hosted = await renderHosted(
    ctx,
    createElement(UnkeyedSkillsPage, { snapshot }),
    snapshot,
    replies,
  );
  await screen.findByRole("button", { name: /review/ });
  return hosted;
}

test("without the generation key, an older generation's uninstall ends busy, shows nothing and closes nothing", async (ctx) => {
  const reply = deferred();
  const { raise, refreshes } = await renderUnkeyed(ctx, {
    uninstallSkill: () => reply.promise,
  });
  const dialog = await openReview();
  fireEvent.click(dialog.getByRole("button", { name: "Uninstall" }));
  const confirmation = await screen.findByRole("alertdialog");
  fireEvent.click(
    within(confirmation).getByRole("button", { name: "Uninstall" }),
  );
  await waitFor(() =>
    assert.equal(dialog.getByRole("button", { name: "Retry" }).disabled, true),
  );
  await raise("onGeneration", "2");
  await act(async () =>
    reply.resolve({
      accepted: true,
      installId: review.installId,
      verificationPending: true,
      reason: null,
    }),
  );
  // Busy ended; the accepted result did not close the dialog.
  assert.equal(dialog.getByRole("button", { name: "Retry" }).disabled, false);
  assert.ok(screen.getByRole("dialog", { name: "review" }));
  assert.equal(refreshes.length, 0);
  assert.equal(shown(mutationFailed), false);
});

test("without the generation key, a definition read for an older generation is read again in the new one", async (ctx) => {
  const replies = [deferred(), deferred()];
  const { raise, sent } = await renderUnkeyed(ctx, {
    skillDetail: () => replies[sent.length - 1].promise,
  });
  await openReview();
  assert.equal(shown("Loading the local definition…"), true);
  await raise("onGeneration", "2");
  await act(async () => replies[0].resolve({ available: false }));
  assert.deepEqual(
    sent.map(([name]) => name),
    ["skillDetail", "skillDetail"],
  );
  assert.equal(shown("The Skill file is temporarily unavailable."), false);
  await act(async () => replies[1].resolve({ available: false }));
  assert.equal(shown("The Skill file is temporarily unavailable."), true);
});
