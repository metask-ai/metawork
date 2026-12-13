import assert from "node:assert/strict";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";

// The model configuration commands and the reasoning effort as the app runs
// them (features/models/hooks.ts), under a HostProvider whose connection
// never talks to a Host. The views they serve are covered by
// composer-controls, model-setup and the whole-App suites.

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

const { act, cleanup, renderHook } =
  await import("./renderer-testing-library.mjs");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { useModelConfiguration, useReasoningEffort } = await vite.ssrLoadModule(
  "/src/features/models/hooks.ts",
);
const { HostProvider } = await vite.ssrLoadModule(
  "/src/services/react/host.tsx",
);
const { useHostCommandPending } = await vite.ssrLoadModule(
  "/src/services/react/host-command.ts",
);
const { AppConnection } = await vite.ssrLoadModule(
  "/src/services/connection.ts",
);
const { feedbackStore } = await vite.ssrLoadModule("/src/stores/feedback.ts");
const { feedbackWriter } = await vite.ssrLoadModule(
  "/src/stores/feedback-writer.ts",
);
const { snapshotWriter } = await vite.ssrLoadModule(
  "/src/stores/snapshot-writer.ts",
);

test.beforeEach(() => {
  snapshotWriter.clear();
  feedbackWriter.clear();
});
test.afterEach(() => {
  cleanup();
  snapshotWriter.clear();
  feedbackWriter.clear();
});
test.after(async () => {
  await vite.close();
  dom.window.close();
});

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

/** The command bar, wired to the feedback store as app/provider.tsx does. */
const commandBar = {
  begin(source, audience) {
    const token = feedbackWriter.begin(source, audience);
    return (status, securityEpoch) =>
      feedbackWriter.settle(token, status, securityEpoch);
  },
};

const requestNames = [
  "refreshModelsCatalog",
  "resetModelsStore",
  "createCustomProvider",
  "createBuiltinProvider",
  "removeCustomModel",
  "testCustomModel",
  "updateCustomProvider",
  "replaceCustomProviderCredential",
  "replaceCustomModel",
  "setModelReasoningEffort",
];

/**
 * The models feature's hooks under a HostProvider whose AppConnection never
 * talks to a Host: the test raises its callbacks and answers each request
 * and each wait for a committed view. The session starts ready in
 * generation "1", security epoch "1".
 */
async function renderModels(ctx) {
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
  const sent = [];
  const client = Object.fromEntries(
    requestNames.map((name) => [
      name,
      (...values) => {
        const reply = deferred();
        sent.push({ name, values, reply });
        return reply.promise;
      },
    ]),
  );
  const view = renderHook(
    () => ({
      configuration: useModelConfiguration(feedbackWriter),
      effort: useReasoningEffort(feedbackWriter),
      configuring: useHostCommandPending("models.configuration"),
      account: useHostCommandPending("account"),
    }),
    {
      wrapper: ({ children }) =>
        createElement(HostProvider, { client, feedback: commandBar }, children),
    },
  );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  await raise("onGeneration", "1");
  await raise("onSecurityInvalidated", "1", "1");
  await raise("onReady", true);
  return {
    view,
    raise,
    refreshes,
    sent,
    /** Chooses an effort for `option`, as the composer asks for it. */
    selectEffort: (option, effort) =>
      view.result.current.effort.select(option, effort, "1"),
  };
}

/**
 * Whether a view takes the answer as accepted: a rejection or `false` is
 * a failure to it, shown the same.
 */
async function accepted(answer) {
  return answer.then(Boolean, () => false);
}

/** Whether `promise` has settled yet. */
async function settledYet(promise) {
  let settled = false;
  promise.then(
    () => (settled = true),
    () => (settled = true),
  );
  await act(async () => {});
  return settled;
}

const feedbackEntry = (key) => feedbackStore.get().entries[key] ?? null;

const kimi = {
  selectionId: "metask:kimi",
  modelRef: { sourceId: "metask", modelId: "kimi" },
  reasoningEffort: { efforts: ["low", "high"], selected: "high" },
};

test("a configuration command holds models.configuration, not account, and one runs at a time", async (ctx) => {
  const app = await renderModels(ctx);
  let created;
  await act(async () => {
    created = app.view.result.current.configuration.createCustomProvider({
      displayName: "example.test",
      protocol: "openai_chat_completions",
      normalizedBaseUrl: "https://example.test/v1/chat/completions",
      apiKey: "fixture-key",
    });
  });
  assert.deepEqual(
    app.sent.map((each) => each.name),
    ["createCustomProvider"],
  );
  assert.equal(app.view.result.current.configuring, true);
  assert.equal(app.view.result.current.account, false);

  // Another configuration command is not sent while it runs.
  let tested;
  await act(async () => {
    tested = app.view.result.current.configuration.testCustomModel(
      "source-1",
      "3",
      "model-a",
      "5",
      "7",
    );
  });
  assert.equal(await accepted(tested), false);
  // Nor is a catalog refresh, which shows that it failed.
  await act(async () => app.view.result.current.configuration.refreshCatalog());
  assert.equal(app.sent.length, 1);
  assert.equal(
    feedbackEntry("models:catalog")?.id,
    "model_setup.catalog_failed",
  );

  await act(async () =>
    app.sent[0].reply.resolve({ accepted: true, errorCode: "none" }),
  );
  // Accepted, it waits for the committed view before it answers.
  assert.equal(app.refreshes.length, 1);
  assert.equal(await settledYet(created), false);
  assert.equal(app.view.result.current.configuring, true);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(await accepted(created), true);
  assert.equal(app.view.result.current.configuring, false);
});

test("a configuration command that the Host refused or that failed reads the committed view before it answers", async (ctx) => {
  const app = await renderModels(ctx);
  let reset;
  await act(async () => {
    reset = app.view.result.current.configuration.resetStore("41");
  });
  assert.deepEqual(app.sent[0].values, ["41"]);
  await act(async () =>
    app.sent[0].reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(await settledYet(reset), false);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(await accepted(reset), false);

  let removed;
  await act(async () => {
    removed = app.view.result.current.configuration.removeCustomModel(
      "source-1",
      "3",
      "7",
      "model-a",
    );
  });
  assert.deepEqual(app.sent[1].values, [
    {
      selection: { sourceId: "source-1", modelId: "model-a" },
      expectedProviderRevision: "3",
      expectedCatalogGeneration: "7",
    },
  ]);
  await act(async () => app.sent[1].reply.reject(new Error("lost reply")));
  assert.equal(app.refreshes.length, 2);
  assert.equal(await settledYet(removed), false);
  // A failed refresh is the connection's to report: the answer stands.
  await act(async () => app.refreshes[1].reject(new Error("no view")));
  assert.equal(await accepted(removed), false);
  assert.equal(app.view.result.current.configuring, false);
});

test("the catalog refresh shows it is under way, then nothing once accepted, or that it failed", async (ctx) => {
  const app = await renderModels(ctx);
  await act(async () => app.view.result.current.configuration.refreshCatalog());
  assert.equal(app.sent[0].name, "refreshModelsCatalog");
  assert.equal(feedbackEntry("models:catalog")?.id, "feedback.pending");
  await act(async () =>
    app.sent[0].reply.resolve({ accepted: true, errorCode: "none" }),
  );
  // The committed view comes first.
  assert.equal(feedbackEntry("models:catalog")?.id, "feedback.pending");
  await act(async () => app.refreshes[0].resolve());
  assert.equal(feedbackEntry("models:catalog"), null);

  await act(async () => app.view.result.current.configuration.refreshCatalog());
  await act(async () =>
    app.sent[1].reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  await act(async () => app.refreshes[1].resolve());
  assert.equal(
    feedbackEntry("models:catalog")?.id,
    "model_setup.catalog_failed",
  );
});

test("an edit of a user-added model runs under models.configuration and answers with what came of it", async (ctx) => {
  const app = await renderModels(ctx);
  let saved;
  // The model is not in the view shown: the edit asks for a review and
  // sends nothing.
  await act(async () => {
    saved = app.view.result.current.configuration.saveCustomModel(
      { customProviders: [] },
      {
        providerId: "source-1",
        expectedProviderRevision: "3",
        expectedCatalogGeneration: "7",
        modelId: "model-a",
        nextModelId: "model-a",
        imageInput: null,
        protocol: "openai_chat_completions",
        endpoint: "https://example.test/v1/chat/completions",
        apiKey: "",
      },
    );
  });
  assert.equal(app.sent.length, 0);
  assert.equal(app.view.result.current.configuring, true);
  assert.equal(app.refreshes.length, 1);
  await act(async () => app.refreshes[0].resolve());
  assert.deepEqual(await saved, {
    accepted: false,
    applied: [],
    source: null,
    modelId: "model-a",
    reviewRequired: true,
  });
  assert.equal(app.view.result.current.configuring, false);
});

test("a reasoning effort is chosen one at a time and shows its result once the committed view is read", async (ctx) => {
  const app = await renderModels(ctx);
  // A model without effort choices sends nothing.
  await act(async () =>
    app.selectEffort({ ...kimi, reasoningEffort: null }, "low"),
  );
  assert.equal(app.sent.length, 0);

  let chosen;
  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  assert.deepEqual(app.sent[0].values, [kimi.modelRef, "low"]);
  assert.equal(app.view.result.current.effort.pending, true);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "feedback.pending",
  );
  await act(async () => app.selectEffort(kimi, "high"));
  assert.equal(app.sent.length, 1);
  // It is no configuration command.
  assert.equal(app.view.result.current.configuring, false);

  await act(async () =>
    app.sent[0].reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "feedback.pending",
  );
  await act(async () => app.refreshes[0].resolve());
  await act(async () => chosen);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "model_picker.effort_unavailable",
  );
  assert.equal(app.view.result.current.effort.pending, false);

  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  await act(async () =>
    app.sent[1].reply.resolve({
      accepted: false,
      errorCode: "persistence_failed",
    }),
  );
  await act(async () => app.refreshes[1].resolve());
  await act(async () => chosen);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "model_picker.effort_not_saved",
  );

  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  await act(async () =>
    app.sent[2].reply.resolve({ accepted: true, errorCode: "none" }),
  );
  await act(async () => app.refreshes[2].resolve());
  await act(async () => chosen);
  assert.equal(feedbackEntry("model-effort:metask:kimi"), null);
});

test("a reasoning effort that failed reads the committed view, then shows it was not saved and why", async (ctx) => {
  const app = await renderModels(ctx);
  await act(async () => snapshotWriter.accept({ securityEpoch: "1" }));
  let chosen;
  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  await act(async () => app.sent[0].reply.reject(new Error("lost reply")));
  assert.equal(app.refreshes.length, 1);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "feedback.pending",
  );
  await act(async () => app.refreshes[0].reject(new Error("no view")));
  await act(async () => chosen);
  const entry = feedbackEntry("model-effort:metask:kimi");
  assert.equal(entry?.id, "model_picker.effort_not_saved");
  assert.equal(entry?.diagnostic, "lost reply");
  assert.equal(app.view.result.current.effort.pending, false);
});
