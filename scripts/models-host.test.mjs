import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { JSDOM } from "jsdom";
import { createElement } from "react";
import { createServer } from "vite";
import { decodeTaskReasoningEffortResult } from "../frontend/src/contracts/decode-contracts.ts";
import { hostFixture } from "./test-support/host-fixture.mjs";
import { loadSettingsPage } from "./test-support/settings-page.mjs";

// The model configuration commands and the reasoning effort as the app runs
// them (features/models/hooks.ts), under a HostProvider whose connection
// never talks to a Host. The views they serve are covered by
// composer-controls, model-setup and the whole-App suites.

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  pretendToBeVisual: true,
  url: "http://localhost/",
});
if (!dom.window.PointerEvent) dom.window.PointerEvent = dom.window.MouseEvent;
Object.assign(globalThis, {
  window: dom.window,
  document: dom.window.document,
  Node: dom.window.Node,
  DocumentFragment: dom.window.DocumentFragment,
  Element: dom.window.Element,
  Event: dom.window.Event,
  HTMLElement: dom.window.HTMLElement,
  HTMLInputElement: dom.window.HTMLInputElement,
  MutationObserver: dom.window.MutationObserver,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  PointerEvent: dom.window.PointerEvent,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
});
Object.defineProperty(globalThis, "navigator", {
  configurable: true,
  value: dom.window.navigator,
});

const { act, cleanup, fireEvent, render, renderHook, screen, within } =
  await import("./renderer-testing-library.mjs");
const { default: userEvent } = await import("@testing-library/user-event");

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});
const { useModelConfiguration, useReasoningEffort } = await vite.ssrLoadModule(
  "/src/features/models/hooks.ts",
);
const { HostProvider, useHostConnection } = await vite.ssrLoadModule(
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
const { isStaleHostCommand } = await vite.ssrLoadModule(
  "/src/services/react/settled-value.ts",
);
const { QuickModelDialog } = await vite.ssrLoadModule(
  "/src/features/models/QuickModelDialog.tsx",
);

const SettingsPage = await loadSettingsPage(vite);
const { I18nContext } = await vite.ssrLoadModule("/src/i18n/context.ts");
const { translate } = await vite.ssrLoadModule("/src/i18n/runtime.ts");

const fixture = JSON.parse(
  readFileSync(
    new URL(
      "../frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      import.meta.url,
    ),
    "utf8",
  ),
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

/** The feedback port, wired to the feedback store as app/provider.tsx does. */
const feedbackPort = {
  begin(source, audience) {
    const token = feedbackWriter.begin(source, audience);
    return (status, securityEpoch) =>
      feedbackWriter.settle(token, status, securityEpoch);
  },
};

const requestNames = [
  "refreshCatalog",
  "createCustomProvider",
  "createBuiltinProvider",
  "removeCustomModel",
  "testCustomModel",
  "updateCustomProvider",
  "replaceCustomProviderCredential",
  "replaceCustomModel",
  "setReasoningEffort",
];

/**
 * A HostProvider whose AppConnection never talks to a Host: the test raises
 * its callbacks and answers each request and each wait for a committed
 * view. `start` renders under it with `render` (or `renderHook`); the
 * session then begins ready in generation "1", security epoch "1".
 */
function hostHarness(ctx) {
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
  const client = {
    models: Object.fromEntries(
      requestNames.map((name) => [
        name,
        (...values) => {
          const reply = deferred();
          sent.push({ name, values, reply });
          return reply.promise;
        },
      ]),
    ),
    tasks: {
      setReasoningEffort(...values) {
        const reply = deferred();
        sent.push({ name: "tasks.setReasoningEffort", values, reply });
        return reply.promise;
      },
    },
  };
  const wrapper = ({ children }) =>
    createElement(
      I18nContext.Provider,
      {
        value: {
          locale: "en-US",
          setLocale() {},
          t: (id, values) => translate("en-US", id, values),
        },
      },
      createElement(HostProvider, { client, feedback: feedbackPort }, children),
    );
  const raise = (name, ...values) =>
    act(() => connections.at(-1).callbacks[name](...values));
  return {
    raise,
    refreshes,
    sent,
    async start(renderUnder) {
      const view = renderUnder(wrapper);
      await raise("onGeneration", "1");
      await raise("onSecurityInvalidated", "1", "1");
      await raise("onReady", true);
      return view;
    },
  };
}

/** The models feature's hooks, and the shared keys as others observe them. */
async function renderModels(ctx) {
  const host = hostHarness(ctx);
  const view = await host.start((wrapper) =>
    renderHook(
      () => ({
        configuration: useModelConfiguration(
          feedbackWriter,
          useHostConnection().generation,
        ),
        effort: useReasoningEffort(),
        configuring: useHostCommandPending("models.configuration"),
        account: useHostCommandPending("account"),
      }),
      { wrapper },
    ),
  );
  return {
    ...host,
    view,
    /** Chooses an effort for `option`, as the composer asks for it. */
    selectEffort: (option, effort) =>
      view.result.current.effort.select(option, effort, null),
  };
}

/**
 * A command's answer, taken as it comes: a rejection is held as `{ error }`,
 * never left unhandled.
 */
function answer(promise) {
  return promise.then(
    (value) => ({ value }),
    (error) => ({ error }),
  );
}

/**
 * Whether a view takes the answer as accepted: a rejection or `false` is
 * a failure to it, shown the same.
 */
async function accepted(answered) {
  return (await answered).value === true;
}

/** Whether the answer is the rejection a view shows nothing for. */
async function stale(answered) {
  return isStaleHostCommand((await answered).error);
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

test("a Task's effort that could not be set while its history or its approval mode was in the way says which", async (ctx) => {
  const app = await renderModels(ctx);
  const told = {
    history_busy: "model_picker.effort_history_busy",
    history_unconfirmed: "model_picker.effort_history_unconfirmed",
    approval_mode_changing: "model_picker.effort_approval_changing",
  };
  const refusals = hostFixture("refused-meanwhile").effort;
  assert.deepEqual(
    refusals.map(({ reason }) => reason),
    Object.keys(told),
  );
  for (const refused of refusals) {
    await act(async () => {
      void app.view.result.current.effort.select(kimi, "low", "3");
    });
    const { name, reply } = app.sent.at(-1);
    assert.equal(name, "tasks.setReasoningEffort");
    assert.equal(app.view.result.current.effort.pending, true);
    await act(async () =>
      // As the Host writes it, and as the client reads that.
      reply.resolve(decodeTaskReasoningEffortResult(refused, "3")),
    );
    await act(async () => app.refreshes.at(-1).resolve());
    assert.equal(feedbackEntry("task-model:3")?.id, told[refused.reason]);
    assert.equal(app.view.result.current.effort.pending, false);
  }
});

test("a configuration command holds models.configuration, not account, and one runs at a time", async (ctx) => {
  const app = await renderModels(ctx);
  let created;
  await act(async () => {
    created = answer(
      app.view.result.current.configuration.createCustomProvider({
        displayName: "example.test",
        protocol: "openai_chat_completions",
        normalizedBaseUrl: "https://example.test/v1/chat/completions",
        apiKey: "fixture-key",
      }),
    );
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
    tested = answer(
      app.view.result.current.configuration.testCustomModel(
        "source-1",
        "3",
        "model-a",
        "5",
        "7",
      ),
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

  const receipt = {
    accepted: true,
    errorCode: "none",
    attemptId: null,
    provider: {
      id: "source-1",
      providerRevision: "3",
      sourceGeneration: "5",
      catalogGeneration: "7",
    },
    securityEpoch: "2",
  };
  await act(async () => app.sent[0].reply.resolve(receipt));
  // Accepted, it waits for the committed view before it answers its receipt.
  assert.equal(app.refreshes.length, 1);
  assert.equal(await settledYet(created), false);
  assert.equal(app.view.result.current.configuring, true);
  await act(async () => app.refreshes[0].resolve());
  assert.deepEqual((await created).value, receipt);
  assert.equal(app.view.result.current.configuring, false);
});

test("a configuration command that the Host refused or that failed reads the committed view before it answers", async (ctx) => {
  const app = await renderModels(ctx);
  let tested;
  await act(async () => {
    tested = answer(
      app.view.result.current.configuration.testCustomModel(
        "source-1",
        "3",
        "model-a",
        "5",
        "7",
      ),
    );
  });
  assert.equal(app.sent[0].name, "testCustomModel");
  await act(async () =>
    app.sent[0].reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  assert.equal(app.refreshes.length, 1);
  assert.equal(await settledYet(tested), false);
  await act(async () => app.refreshes[0].resolve());
  assert.equal(await accepted(tested), false);

  let removed;
  await act(async () => {
    removed = answer(
      app.view.result.current.configuration.removeCustomModel(
        "source-1",
        "3",
        "7",
        "model-a",
      ),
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
  assert.equal(app.sent[0].name, "refreshCatalog");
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
    saved = answer(
      app.view.result.current.configuration.saveCustomModel(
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
      ),
    );
  });
  assert.equal(app.sent.length, 0);
  assert.equal(app.view.result.current.configuring, true);
  assert.equal(app.refreshes.length, 1);
  await act(async () => app.refreshes[0].resolve());
  assert.deepEqual((await saved).value, {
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

  // What was saved could not be read: choosing again would change nothing.
  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  await act(async () =>
    app.sent[2].reply.resolve({ accepted: false, errorCode: "read_failed" }),
  );
  await act(async () => app.refreshes[2].resolve());
  await act(async () => chosen);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "model_picker.effort_read_failed",
  );

  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  await act(async () =>
    app.sent[3].reply.resolve({ accepted: true, errorCode: "none" }),
  );
  await act(async () => app.refreshes[3].resolve());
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

test("a configuration answer that arrives in a newer generation is not the view's: no committed view, rejected as stale", async (ctx) => {
  const app = await renderModels(ctx);
  let created;
  await act(async () => {
    created = answer(
      app.view.result.current.configuration.createBuiltinProvider({
        providerId: "deepseek",
        baseUrl: "https://api.deepseek.com",
        apiKey: "fixture-key",
      }),
    );
  });
  let tested;
  await act(async () => {
    tested = answer(
      app.view.result.current.configuration.testCustomModel(
        "source-1",
        "3",
        "model-a",
        "5",
        "7",
      ),
    );
  });
  // Held back: the first one runs.
  assert.equal(app.sent.length, 1);
  assert.equal(await accepted(tested), false);
  assert.equal(await stale(tested), false);
  await app.raise("onGeneration", "2");
  // In the new generation nothing is in flight.
  assert.equal(app.view.result.current.configuring, false);
  await act(async () =>
    app.sent[0].reply.resolve({ accepted: true, errorCode: "none" }),
  );
  assert.equal(await stale(created), true);
  assert.equal(app.refreshes.length, 0);

  let removed;
  await act(async () => {
    removed = answer(
      app.view.result.current.configuration.removeCustomModel(
        "source-1",
        "3",
        "7",
        "model-a",
      ),
    );
  });
  assert.equal(app.view.result.current.configuring, true);
  await app.raise("onGeneration", "3");
  await act(async () => app.sent[1].reply.reject(new Error("rejected late")));
  assert.equal(await stale(removed), true);
  assert.equal(app.refreshes.length, 0);
});

test("an edit of a user-added model that ends in a newer generation is rejected as stale", async (ctx) => {
  const app = await renderModels(ctx);
  let saved;
  await act(async () => {
    saved = answer(
      app.view.result.current.configuration.saveCustomModel(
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
      ),
    );
  });
  assert.equal(app.refreshes.length, 1);
  await app.raise("onGeneration", "2");
  await act(async () => app.refreshes[0].resolve());
  assert.equal(await stale(saved), true);
  assert.equal(app.view.result.current.configuring, false);
});

for (const nextModelId of ["model-a", "model-b"])
  test(`an edit whose new key empties the view goes on once it is read again${nextModelId === "model-a" ? "" : ", with the model still to change"}`, async (ctx) => {
    const app = await renderModels(ctx);
    let saved;
    await act(async () => {
      saved = answer(
        app.view.result.current.configuration.saveCustomModel(
          { customProviders: [team] },
          {
            providerId: team.id,
            expectedProviderRevision: team.providerRevision,
            expectedCatalogGeneration: team.catalogGeneration,
            modelId: "model-a",
            nextModelId,
            imageInput: team.models[0].metadata.capabilities.imageInput ?? null,
            protocol: team.protocol,
            endpoint: team.normalizedBaseUrl,
            apiKey: "fixture-key",
          },
        ),
      );
    });
    const names = () => app.sent.map((each) => each.name);
    const accept = (at) =>
      act(async () =>
        app.sent[at].reply.resolve({ accepted: true, errorCode: "none" }),
      );
    /** The view the connection reads next, in the order it raises it. */
    const read = async (at, securityEpoch, source) => {
      await act(async () => {
        snapshotWriter.accept({
          securityEpoch,
          models: { customProviders: [source] },
        });
        app.refreshes[at].resolve();
      });
      await app.raise("onReady", true);
    };
    assert.deepEqual(names(), ["replaceCustomProviderCredential"]);
    // The Host never saw this key: the security epoch moves, and nothing is
    // ready until a view of the new one is read. The connection is the same.
    await app.raise("onReady", false);
    await app.raise("onSecurityInvalidated", "2", "1");
    snapshotWriter.clear();
    await accept(0);
    assert.equal(app.refreshes.length, 1);
    assert.equal(await settledYet(saved), false);
    const keyed = { ...team, providerRevision: "8" };
    await read(0, "2", keyed);
    const steps = ["api_key"];
    if (nextModelId !== "model-a") {
      assert.deepEqual(names(), [
        "replaceCustomProviderCredential",
        "replaceCustomModel",
      ]);
      await accept(1);
      await read(1, "2", {
        ...keyed,
        providerRevision: "9",
        catalogGeneration: "14",
        models: [{ ...team.models[0], id: nextModelId }],
      });
      steps.push("model_id");
    }
    // The edit as a whole reads the view once more before it answers.
    await act(async () => app.refreshes.at(-1).resolve());
    const { value } = await saved;
    assert.equal(value?.accepted, true);
    assert.equal(value.reviewRequired, false);
    assert.deepEqual(value.applied, steps);
    assert.equal(app.sent.length, steps.length);
  });

for (const during of ["its command", "the view read after it"])
  test(`an edit of a user-added model sends nothing more once a newer generation began during ${during}`, async (ctx) => {
    const app = await renderModels(ctx);
    const address = "https://other.test/v1/responses";
    let saved;
    await act(async () => {
      saved = answer(
        app.view.result.current.configuration.saveCustomModel(
          { customProviders: [team] },
          {
            providerId: team.id,
            expectedProviderRevision: team.providerRevision,
            expectedCatalogGeneration: team.catalogGeneration,
            modelId: "model-a",
            nextModelId: "model-a",
            imageInput: team.models[0].metadata.capabilities.imageInput ?? null,
            protocol: team.protocol,
            endpoint: address,
            apiKey: "fixture-key",
          },
        ),
      );
    });
    const names = () => app.sent.map((each) => each.name);
    assert.deepEqual(names(), ["updateCustomProvider"]);
    const reconnect = async () => {
      await app.raise("onGeneration", "2");
      await app.raise("onSecurityInvalidated", "1", "2");
      await app.raise("onReady", true);
      // The new connection shows what the first command did.
      snapshotWriter.accept({
        securityEpoch: "1",
        models: {
          customProviders: [
            { ...team, normalizedBaseUrl: address, providerRevision: "8" },
          ],
        },
      });
    };
    if (during === "its command") await reconnect();
    await act(async () =>
      app.sent[0].reply.resolve({ accepted: true, errorCode: "none" }),
    );
    if (during !== "its command") await reconnect();
    await act(async () => app.refreshes.forEach((gate) => gate.resolve()));
    assert.deepEqual(names(), ["updateCustomProvider"]);
    await act(async () => app.refreshes.forEach((gate) => gate.resolve()));
    assert.equal(await stale(saved), true);
  });

test("a catalog refresh that ends in a newer generation reads no committed view and settles nothing", async (ctx) => {
  const app = await renderModels(ctx);
  await act(async () => app.view.result.current.configuration.refreshCatalog());
  await app.raise("onGeneration", "2");
  await act(async () =>
    app.sent[0].reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  assert.equal(app.refreshes.length, 0);
  // The App resets the feedback at a new generation; this one is left as
  // it began, never settled as a failure.
  assert.equal(feedbackEntry("models:catalog")?.id, "feedback.pending");
});

test("a reasoning effort that ends in a newer generation is dropped, and a choice can be made at once in the new one", async (ctx) => {
  const app = await renderModels(ctx);
  let chosen;
  await act(async () => {
    chosen = app.selectEffort(kimi, "low");
  });
  assert.equal(app.view.result.current.effort.pending, true);
  await app.raise("onGeneration", "2");
  // The new generation has no choice in flight: a new one is sent.
  assert.equal(app.view.result.current.effort.pending, false);
  let second;
  await act(async () => {
    second = app.selectEffort(kimi, "high");
  });
  assert.equal(app.sent.length, 2);
  assert.equal(app.view.result.current.effort.pending, true);
  // The old answer reads no committed view and shows nothing.
  await act(async () =>
    app.sent[0].reply.resolve({
      accepted: false,
      errorCode: "persistence_failed",
    }),
  );
  await act(async () => chosen);
  assert.equal(app.refreshes.length, 0);
  assert.equal(
    feedbackEntry("model-effort:metask:kimi")?.id,
    "feedback.pending",
  );
  assert.equal(app.view.result.current.effort.pending, true);
  await act(async () =>
    app.sent[1].reply.resolve({ accepted: true, errorCode: "none" }),
  );
  await act(async () => app.refreshes[0].resolve());
  await act(async () => second);
  assert.equal(feedbackEntry("model-effort:metask:kimi"), null);
  assert.equal(app.view.result.current.effort.pending, false);
});

const team = {
  id: "source-team",
  builtinProviderId: null,
  displayName: "Team",
  protocol: "openai_responses",
  normalizedBaseUrl: "https://example.test/v1/responses",
  state: "ready",
  credentialStatus: "ready",
  enabled: true,
  providerRevision: "7",
  sourceGeneration: "11",
  catalogGeneration: "13",
  models: [
    {
      id: "model-a",
      displayName: "Model A",
      metadata: structuredClone(fixture.models.providers[0].models[0].metadata),
      metadataProvenance: "unknown",
      testStatus: "connected",
      ready: true,
    },
  ],
};

/**
 * The Models settings as the App composes them, with this feature's
 * commands, and one form across generations: without the generation key
 * the App gives the user-added models, so what a stale answer leaves is
 * what the view itself does with it.
 */
function UnkeyedModelSettings({ models }) {
  const configuration = useModelConfiguration(
    feedbackWriter,
    useHostConnection().generation,
  );
  const busy = useHostCommandPending("models.configuration");
  return createElement(SettingsPage, {
    modelContext: "one form",
    webLink: { failedLabel: "Could not open", onOpen: async () => false },
    aboutContent: null,
    account: fixture.account,
    metaskStopTargets: 0,
    models,
    automaticWorkspaceRoot: fixture.automaticWorkspaceRoot,
    customProviderCapabilities: {
      management: true,
      secretCapture: true,
      modelTest: true,
    },
    focusTarget: "title",
    initialSection: "models",
    disabled: false,
    accountDisabled: false,
    executionDisabled: busy,
    cancelDisabled: false,
    onBack() {},
    onCancel() {},
    onChooseAutomaticWorkspaceRoot: async () => false,
    onResetAutomaticWorkspaceRoot: async () => false,
    onRetryAutomaticWorkspaceRoot: async () => false,
    onCreateCustomProvider: async (input) =>
      (await configuration.createCustomProvider(input)).accepted,
    onCreateBuiltinProvider: async (input) =>
      (await configuration.createBuiltinProvider(input)).accepted,
    onSaveCustomModel: (input) => configuration.saveCustomModel(models, input),
    onRemoveCustomModel: configuration.removeCustomModel,
    onTestCustomModel: configuration.testCustomModel,
    onBeginLogin() {},
    onRetryRefresh() {},
    onRefreshAccountSummary() {},
    onOpenRecharge() {},
    onLogout() {},
  });
}

/** UnkeyedModelSettings on `models`, under a Host session of its own. */
async function renderModelSettings(ctx, models) {
  const host = hostHarness(ctx);
  await host.start((wrapper) =>
    render(createElement(UnkeyedModelSettings, { models }), { wrapper }),
  );
  return host;
}

const text = (id, values) => translate("en-US", id, values);

/**
 * Asserts that nothing is shown, comparing presence and never the element:
 * a failed assert.equal on a jsdom element builds its message by inspecting
 * the element through its getters, which runs to gigabytes in a second.
 */
function assertNotShown(element, what) {
  assert.ok(element === null, `${what} is still shown`);
}
const shown = (words) => document.body.textContent.includes(words);

test("without the generation key, a removal answered in a newer generation ends what is in flight and shows no failure", async (ctx) => {
  const app = await renderModelSettings(ctx, {
    ...fixture.models,
    customProviders: [team],
  });
  fireEvent.click(screen.getByRole("button", { name: text("common.remove") }));
  const dialog = within(
    screen.getByRole("alertdialog", {
      name: text("settings.custom_model_remove_confirm"),
    }),
  );
  // Cancel is held while the removal is in flight.
  const cancel = () =>
    dialog.getByRole("button", { name: text("common.cancel") });
  fireEvent.click(dialog.getByRole("button", { name: text("common.remove") }));
  await act(async () => {});
  assert.equal(app.sent.at(-1).name, "removeCustomModel");
  assert.equal(cancel().disabled, true);
  await app.raise("onGeneration", "2");
  await act(async () =>
    app.sent
      .at(-1)
      .reply.resolve({ accepted: false, errorCode: "unavailable" }),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(cancel().disabled, false);
  assert.equal(shown(text("settings.custom_model_remove_failed")), false);
});

test("without the generation key, a model test answered in a newer generation shows no failure", async (ctx) => {
  const app = await renderModelSettings(ctx, {
    ...fixture.models,
    customProviders: [team],
  });
  fireEvent.click(
    screen.getByRole("button", { name: text("settings.custom_model_test") }),
  );
  await act(async () => {});
  assert.equal(app.sent.at(-1).name, "testCustomModel");
  await app.raise("onGeneration", "2");
  await act(async () => app.sent.at(-1).reply.reject(new Error("lost reply")));
  assert.equal(app.refreshes.length, 0);
  assert.equal(
    shown(
      text("settings.custom_model_test_start_failed", { model: "Model A" }),
    ),
    false,
  );
});

test("without the generation key, a model added in an older generation ends what is in flight and shows no failure", async (ctx) => {
  const app = await renderModelSettings(ctx, fixture.models);
  const user = userEvent.setup({ document });
  await user.click(
    screen.getByRole("button", { name: text("settings.custom_model_add") }),
  );
  const dialog = within(
    screen.getByRole("dialog", { name: text("settings.custom_model_add") }),
  );
  await user.click(dialog.getByRole("combobox", { name: "Model vendor" }));
  await user.click(
    await screen.findByRole("option", { name: "DeepSeek", exact: true }),
  );
  await user.type(dialog.getByLabelText("API key"), "fixture-key");
  await user.type(
    dialog.getByRole("combobox", { name: "Model ID" }),
    "deepseek-flash",
  );
  // The form's submit button: "Save", and "Saving…" while in flight.
  const save = () =>
    dialog.getByRole("button", {
      name: new RegExp(`^(${text("common.save")}|${text("common.saving")})$`),
    });
  await user.click(save());
  assert.equal(app.sent.at(-1).name, "createBuiltinProvider");
  assert.equal(save().disabled, true);
  await app.raise("onGeneration", "2");
  await act(async () =>
    app.sent
      .at(-1)
      .reply.resolve({ accepted: false, errorCode: "invalid_provider" }),
  );
  assert.equal(app.refreshes.length, 0);
  assert.equal(save().disabled, false);
  assertNotShown(dialog.queryByRole("alert"), "a failure");
});

test("without the generation key, an edit that ends in an older generation leaves the form as it was and shows no review", async (ctx) => {
  const app = await renderModelSettings(ctx, {
    ...fixture.models,
    customProviders: [team],
  });
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("button", { name: "Edit", exact: true }));
  const dialog = within(screen.getByRole("dialog", { name: "Edit model" }));
  await user.type(dialog.getByLabelText("API key"), "fixture-key");
  // The form's submit button: "Save", and "Saving…" while in flight.
  const save = () =>
    dialog.getByRole("button", {
      name: new RegExp(`^(${text("common.save")}|${text("common.saving")})$`),
    });
  await user.click(save());
  assert.equal(app.sent.at(-1).name, "replaceCustomProviderCredential");
  assert.equal(save().disabled, true);
  await app.raise("onGeneration", "2");
  await act(async () =>
    app.sent.at(-1).reply.resolve({ accepted: true, errorCode: "none" }),
  );
  // The edit ends with that answer: it reads no view in a generation that is
  // not its own.
  assert.equal(app.refreshes.length, 0);
  assert.equal(save().disabled, false);
  assert.ok(screen.queryByRole("dialog", { name: "Edit model" }) !== null);
  assert.equal(shown(text("settings.model_edit_review")), false);
});

async function quickModel(ctx) {
  const app = hostHarness(ctx);
  let closed = 0;
  const snapshot = {
    ...fixture,
    securityEpoch: "1",
    capabilities: {
      ...fixture.capabilities,
      customProviderManagement: true,
      customProviderSecretCapture: true,
      customModelTest: true,
    },
    models: {
      ...fixture.models,
      persistenceHealth: "ready",
      customProviders: [team],
    },
  };
  const ui = (models) => createElement(QuickHarness, { models });
  function QuickHarness({ models }) {
    return createElement(QuickModelDialog, {
      models,
      configuration: useModelConfiguration(
        feedbackWriter,
        useHostConnection().generation,
      ),
      returnFocus: { current: null },
      onClose: () => {
        closed++;
      },
      onManage: () => {},
    });
  }
  snapshotWriter.accept(snapshot);
  const view = await app.start((wrapper) => render(null, { wrapper }));
  view.rerender(ui(snapshot.models));
  async function invalidate() {
    snapshotWriter.clear();
    snapshot.securityEpoch = "2";
    await act(async () => {
      await app.raise("onReady", false);
      await app.raise("onSecurityInvalidated", "2", "1");
      view.rerender(
        ui({
          ...snapshot.models,
          builtinProviderPresets: [],
          customProviders: [],
        }),
      );
    });
  }
  async function publish(...sources) {
    const models = { ...snapshot.models, customProviders: [team, ...sources] };
    await act(async () => {
      snapshotWriter.accept({ ...snapshot, models });
      view.rerender(ui(models));
    });
  }
  async function answerLast(accepted = true) {
    await act(async () =>
      app.sent.at(-1).reply.resolve({
        accepted,
        errorCode: accepted ? "none" : "invalid_provider",
      }),
    );
    await act(async () => app.refreshes.at(-1).resolve());
  }
  /** Answers the create with its receipt: the source it names (null:
   * refused) and the security epoch the Host answered in. */
  async function answerCreate(source, securityEpoch = snapshot.securityEpoch) {
    assert.match(app.sent.at(-1).name, /^create(Builtin|Custom)Provider$/);
    await act(async () =>
      app.sent.at(-1).reply.resolve({
        accepted: source !== null,
        errorCode: source ? "none" : "invalid_provider",
        attemptId: null,
        provider: source && {
          id: source.id,
          providerRevision: source.providerRevision,
          sourceGeneration: source.sourceGeneration,
          catalogGeneration: source.catalogGeneration,
        },
        securityEpoch,
      }),
    );
    await act(async () => app.refreshes.at(-1).resolve());
  }
  return {
    ...app,
    snapshot,
    invalidate,
    publish,
    answerLast,
    answerCreate,
    closed: () => closed,
  };
}

function savedSource(testStatus) {
  return {
    ...team,
    id: "fresh",
    builtinProviderId: "glm",
    protocol: "openai_chat_completions",
    normalizedBaseUrl: "https://open.bigmodel.cn/api/paas/v4/chat/completions",
    state: testStatus === "connected" ? "ready" : "configuring",
    models: [
      {
        ...team.models[0],
        id: "typed-id",
        testStatus,
        ready: testStatus === "connected",
      },
    ],
  };
}

test("quick add tests the committed source and retries its test only, closing on verified readiness", async (ctx) => {
  const app = await quickModel(ctx);
  const user = userEvent.setup({ document });
  assert.equal(screen.queryByLabelText("Image input"), null);
  assert.equal(screen.queryByLabelText("API URL"), null);
  const submit = () =>
    user.click(screen.getByRole("button", { name: "Test and save" }));
  await submit();
  assert.equal(app.sent.length, 0);
  const key = screen.getByLabelText("API key");
  assert.ok(document.activeElement === key);
  assert.equal(key.type, "password");
  await user.type(key, "fixture-key");
  await user.click(screen.getByRole("button", { name: "Show API key" }));
  assert.equal(key.type, "text");
  await user.type(screen.getByLabelText("Model ID"), "typed-id");
  await submit();
  assert.equal(app.sent.length, 1);
  assert.equal(app.sent[0].name, "createBuiltinProvider");
  assert.equal(
    app.sent[0].values[0].model.metadata.capabilities.imageInput,
    null,
  );
  assert.equal(key.value, "");
  await app.publish(savedSource("untested"));
  await app.answerCreate(savedSource("untested"));
  assert.equal(app.sent[1].name, "testCustomModel");
  assert.deepEqual(app.sent[1].values, ["fresh", "7", "typed-id", "11", "13"]);
  await app.publish(savedSource("testing"));
  await app.answerLast();
  assert.equal(app.closed(), 0);
  await app.publish(savedSource("failed"));
  await user.click(screen.getByRole("button", { name: "Test again" }));
  assert.equal(app.sent[2].name, "testCustomModel");
  assert.deepEqual(app.sent[2].values, app.sent[1].values);
  await app.publish(savedSource("testing"));
  await app.answerLast();
  assert.equal(app.closed(), 0);
  await app.publish(savedSource("connected"));
  assert.equal(app.closed(), 1);
  assert.equal(app.sent.length, 3);
});

test("quick add validates custom endpoints, requires Gemini confirmation and tests the source its receipt names", async (ctx) => {
  const app = await quickModel(ctx);
  const user = userEvent.setup({ document });
  await user.click(screen.getByRole("combobox", { name: "Provider" }));
  await user.click(
    await screen.findByRole("option", { name: "Custom / other service" }),
  );
  const address = screen.getByLabelText("API URL");
  const key = screen.getByLabelText("API key");
  const model = screen.getByLabelText("Model ID");
  const submit = () =>
    user.click(screen.getByRole("button", { name: "Test and save" }));
  await user.type(address, "https://example.test");
  await user.type(key, "test-fixture");
  await user.type(model, "model-a");
  await submit();
  assert.equal(app.sent.length, 0);
  assert.equal(model.value, "model-a");
  assert.ok(document.activeElement === address);
  await user.click(screen.getByRole("checkbox"));
  await submit();
  assert.equal(app.sent[0].name, "createCustomProvider");
  assert.equal(app.sent[0].values[0].protocol, "gemini_native");
  assert.equal(key.value, "");
  await app.answerCreate(null);
  assert.equal(screen.getByLabelText("Model ID").value, "model-a");
  assert.equal(screen.getByLabelText("API key").value, "");
  await user.type(screen.getByLabelText("API key"), "second-fixture");
  await submit();
  const fresh = {
    ...team,
    protocol: "gemini_native",
    normalizedBaseUrl: "https://example.test",
    models: [{ ...team.models[0], testStatus: "untested", ready: false }],
  };
  // Two new sources alike: the receipt says which one this create made.
  const made = { ...fresh, id: "source-b", providerRevision: "17" };
  await app.publish({ ...fresh, id: "source-a" }, made);
  await app.answerCreate(made);
  assert.equal(app.sent.length, 3);
  assert.equal(app.sent[2].name, "testCustomModel");
  assert.deepEqual(app.sent[2].values, [
    "source-b",
    "17",
    "model-a",
    "11",
    "13",
  ]);
  assert.equal(screen.queryByRole("button", { name: "Manage" }), null);
  assert.equal(app.closed(), 0);
});

test("quick add avoids testing an unconfirmed creation or reusing its submitted credential", async (ctx) => {
  const app = await quickModel(ctx);
  const user = userEvent.setup({ document });
  const key = screen.getByLabelText("API key");
  const submit = () =>
    user.click(screen.getByRole("button", { name: "Test and save" }));
  fireEvent.change(key, { target: { value: "x".repeat(4097) } });
  await submit();
  assert.equal(app.sent.length, 0);
  assert.equal(key.value, "");
  await user.type(key, "fixture-key");
  await user.type(screen.getByLabelText("Model ID"), "typed-id");
  await submit();
  await act(async () => app.sent[0].reply.reject(new Error("no response")));
  await app.publish(savedSource("untested"));
  await act(async () => app.refreshes[0].resolve());
  assert.equal(app.sent.length, 1);
  assert.equal(screen.queryByLabelText("API key"), null);
  assert.equal(screen.queryByRole("button", { name: "Test and save" }), null);
  assert.ok(screen.getByRole("button", { name: "Manage" }));
  assert.equal(app.closed(), 0);
});

test("quick add offers Host model IDs by click while keeping free text and closing the choices on edit", async (ctx) => {
  const app = await quickModel(ctx);
  const user = userEvent.setup({ document });
  const input = screen.getByLabelText("Model ID");
  const trigger = screen.getByRole("button", {
    name: "Show available model IDs",
  });
  assert.equal(screen.queryByRole("listbox"), null);
  await user.click(trigger);
  await user.click(await screen.findByRole("option", { name: "glm-5.4" }));
  assert.equal(input.value, "glm-5.4");
  await user.click(input);
  assert.ok(await screen.findByRole("option", { name: "glm-5.3" }));
  await user.keyboard("-custom");
  assert.equal(input.value, "glm-5.4-custom");
  assert.equal(screen.queryByRole("listbox"), null);
  assert.equal(app.sent.length, 0);
});

async function submitNewModel(ctx) {
  const app = await quickModel(ctx);
  const user = userEvent.setup({ document });
  await user.type(screen.getByLabelText("API key"), "fixture-key");
  await user.type(screen.getByLabelText("Model ID"), "typed-id");
  await user.click(screen.getByRole("button", { name: "Test and save" }));
  assert.equal(app.sent[0].name, "createBuiltinProvider");
  return app;
}

test("new credentials revoke the old view before a fresh snapshot starts the exact model test", async (ctx) => {
  const app = await submitNewModel(ctx);
  await app.invalidate();
  assert.equal(app.closed(), 0);
  assert.equal(screen.queryByLabelText("API key"), null);
  await app.publish(savedSource("untested"));
  // The receipt answers in the epoch the new key moved to.
  await app.answerCreate(savedSource("untested"), "2");
  assert.equal(app.sent.length, 1);
  await app.raise("onReady", true);
  assert.equal(app.sent[1].name, "testCustomModel");
  assert.deepEqual(app.sent[1].values, ["fresh", "7", "typed-id", "11", "13"]);
  assert.equal(screen.getByLabelText("Model ID").value, "typed-id");
  await app.publish(savedSource("testing"));
  await app.answerLast();
  assert.equal(app.closed(), 0);
  await app.publish(savedSource("connected"));
  assert.equal(app.closed(), 1);
  assert.equal(app.sent.length, 2);
});

for (const state of ["signed_out", "authenticated"]) {
  test(
    "quick add does not continue a submitted request after account change to " +
      state,
    async (ctx) => {
      const app = await submitNewModel(ctx);
      await app.invalidate();
      const savedAccount = app.snapshot.account;
      app.snapshot.account = {
        ...savedAccount,
        state,
        accountId: state === "signed_out" ? "" : "different-account",
      };
      await app.publish(savedSource("untested"));
      assert.equal(app.closed(), 1);
      app.snapshot.account = savedAccount;
      await app.publish(savedSource("untested"));
      await app.raise("onReady", true);
      await app.answerCreate(savedSource("untested"));
      assert.equal(app.sent.length, 1);
    },
  );
}

test("a disconnected quick add cannot test after reconnect", async (ctx) => {
  const app = await submitNewModel(ctx);
  await app.raise("onReady", false);
  assert.equal(app.closed(), 1);
  await app.publish(savedSource("untested"));
  await app.raise("onReady", true);
  await app.answerCreate(savedSource("untested"));
  assert.equal(app.sent.length, 1);
});

test("quick add stays open while its create is unanswered, whatever the epoch does, and tests in the epoch the receipt names", async (ctx) => {
  const app = await submitNewModel(ctx);
  await app.invalidate();
  await app.raise("onSecurityInvalidated", "3", "1");
  app.snapshot.securityEpoch = "3";
  await app.publish(savedSource("untested"));
  assert.equal(app.closed(), 0);
  await app.raise("onReady", true);
  assert.equal(app.closed(), 0);
  assert.equal(screen.getByLabelText("Model ID").value, "typed-id");
  await app.answerCreate(savedSource("untested"), "3");
  assert.equal(app.sent.length, 2);
  assert.equal(app.sent[1].name, "testCustomModel");
  assert.deepEqual(app.sent[1].values, ["fresh", "7", "typed-id", "11", "13"]);
  assert.equal(app.closed(), 0);
});

test("quick add reviews a create whose receipt names an epoch the view has moved past", async (ctx) => {
  const app = await submitNewModel(ctx);
  await app.invalidate();
  await app.raise("onSecurityInvalidated", "3", "1");
  app.snapshot.securityEpoch = "3";
  await app.publish(savedSource("untested"));
  await app.raise("onReady", true);
  // The Host answered in epoch 2; epoch 3 came after: another change.
  await app.answerCreate(savedSource("untested"), "2");
  assert.ok(await screen.findByRole("button", { name: "Manage" }));
  assert.ok(screen.getByText(text("quick_model.review")));
  assert.equal(app.sent.length, 1);
  assert.equal(app.closed(), 0);
});

test("quick add does not take a move it did not cause for its own: a key too short to be held moves nothing", async (ctx) => {
  const app = await submitNewModel(ctx);
  // Elsewhere, a key joins while this create runs.
  await app.invalidate();
  await app.publish(savedSource("untested"));
  await app.raise("onReady", true);
  // This create's placeholder key moved nothing: the Host answered in epoch 1.
  await app.answerCreate(savedSource("untested"), "1");
  assert.ok(await screen.findByRole("button", { name: "Manage" }));
  assert.ok(screen.getByText(text("quick_model.review")));
  assert.equal(app.sent.length, 1);
  assert.equal(app.closed(), 0);
});

test("quick add reviews a source that changed between its receipt and the view", async (ctx) => {
  const app = await submitNewModel(ctx);
  // Another window edited the new source before this one read the view.
  await app.publish({ ...savedSource("untested"), providerRevision: "8" });
  await app.answerCreate(savedSource("untested"));
  assert.ok(await screen.findByRole("button", { name: "Manage" }));
  assert.ok(screen.getByText(text("quick_model.review")));
  assert.equal(app.sent.length, 1);
  assert.equal(app.closed(), 0);
});

test("quick add ignores a connected result from a replaced provider", async (ctx) => {
  const app = await submitNewModel(ctx);
  await app.publish(savedSource("untested"));
  await app.answerCreate(savedSource("untested"));
  await app.publish(savedSource("testing"));
  await app.answerLast();
  await app.publish({ ...savedSource("connected"), providerRevision: "8" });
  assert.equal(app.closed(), 0);
  assert.ok(screen.getByRole("button", { name: "Manage" }));
  assert.equal(app.sent.length, 2);
});
