import assert from "node:assert/strict";
import test from "node:test";
import { editCustomModel } from "../frontend/src/features/models/edit-custom-model.ts";
import { inspectModelEndpoint } from "../frontend/src/features/models/model-connection.ts";
import {
  declareImageInput,
  emptyModelMetadata,
} from "../frontend/src/features/models/model-declaration.ts";
// Declarations the edit form never shows, which a replace must still carry.
function declaredMetadata() {
  const metadata = emptyModelMetadata();
  metadata.maxInputTokens = "200000";
  metadata.capabilities.imageInput = true;
  metadata.capabilities.thinking.supported = true;
  return metadata;
}
function harness(options = {}) {
  const source = {
    id: "model-source",
    builtinProviderId: null,
    displayName: "example.com",
    protocol: "openai_responses",
    normalizedBaseUrl: "https://example.com/v1/responses",
    providerRevision: "7",
    catalogGeneration: "11",
    sourceGeneration: "13",
    credentialStatus: "ready",
    models: [
      { id: "old", displayName: "Old model", metadata: declaredMetadata() },
    ],
  };
  const models = { customProviders: [source] };
  const calls = [];
  const accepted = { accepted: true, errorCode: "none" };
  const increment = () =>
    (source.providerRevision = String(BigInt(source.providerRevision) + 1n));
  const client = {
    async updateCustomProvider(input) {
      calls.push(["address", input]);
      if (options.throwAddress) throw Error("connection lost");
      Object.assign(source, {
        protocol: input.protocol,
        normalizedBaseUrl: input.normalizedBaseUrl,
      });
      increment();
      return accepted;
    },
    async replaceCustomProviderCredential(id, revision, key) {
      calls.push(["api_key", { id, revision, key }]);
      increment();
      if (options.failKey)
        return { accepted: false, errorCode: "credential_write_failed" };
      return accepted;
    },
    async replaceCustomModel(input) {
      calls.push(["model", input]);
      const { metadata } = options.keepDeclaration
        ? source.models[0]
        : input.replacement;
      source.models = [{ ...input.replacement, metadata }];
      increment();
      source.catalogGeneration = "12";
      return accepted;
    },
  };
  const input = {
    providerId: source.id,
    expectedProviderRevision: "7",
    expectedCatalogGeneration: "11",
    modelId: "old",
    nextModelId: "new",
    imageInput: true,
    protocol: "anthropic_messages",
    endpoint: "https://other.example/v1/messages",
    apiKey: "test-key",
  };
  const refresh = async () => {
    if (options.failRefresh) throw Error("observation failed");
    return structuredClone(models);
  };
  return { source, models, client, calls, input, refresh };
}
test("editing observes canonical revisions between address, credential and model mutations", async () => {
  const h = harness();
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    h.refresh,
    h.input,
  );
  assert.equal(result.accepted, true);
  assert.deepEqual(result.applied, ["address", "api_key", "model_id"]);
  assert.equal(h.calls[0][1].expectedProviderRevision, "7");
  assert.equal(h.calls[1][1].revision, "8");
  assert.equal(h.calls[2][1].expectedProviderRevision, "9");
  assert.equal(h.calls[2][1].expectedCatalogGeneration, "11");
  assert.equal(result.source.providerRevision, "10");
  assert.equal(result.modelId, "new");
});
test("a rejected credential replacement stops remaining writes and returns the latest partial state", async () => {
  const h = harness({ failKey: true });
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    h.refresh,
    h.input,
  );
  assert.equal(result.accepted, false);
  assert.equal(result.reviewRequired, false);
  assert.deepEqual(result.applied, ["address"]);
  assert.equal(result.source.providerRevision, "9");
  assert.equal(result.modelId, "old");
  assert.deepEqual(
    h.calls.map((c) => c[0]),
    ["address", "api_key"],
  );
});
test("stale or uncertain edits require review and never replay writes", async () => {
  for (const options of [{ throwAddress: true }, { failRefresh: true }, {}]) {
    const h = harness(options);
    if (!Object.keys(options).length) h.input.expectedProviderRevision = "6";
    const result = await editCustomModel(
      h.client,
      structuredClone(h.models),
      h.refresh,
      h.input,
    );
    assert.equal(result.accepted, false);
    assert.equal(result.reviewRequired, true);
    assert.equal(h.calls.length, Object.keys(options).length ? 1 : 0);
  }
});
test("a preset edit can keep its credential and change only its model", async () => {
  const h = harness();
  h.source.builtinProviderId = "deepseek";
  Object.assign(h.input, {
    protocol: h.source.protocol,
    endpoint: h.source.normalizedBaseUrl,
    apiKey: "",
  });
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    h.refresh,
    h.input,
  );
  assert.equal(result.accepted, true);
  assert.deepEqual(
    h.calls.map((c) => c[0]),
    ["model"],
  );
});
test("a renamed model keeps every declaration Host holds for it", async () => {
  const h = harness();
  Object.assign(h.input, {
    protocol: h.source.protocol,
    endpoint: h.source.normalizedBaseUrl,
    apiKey: "",
  });
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    h.refresh,
    h.input,
  );
  assert.equal(result.accepted, true);
  assert.deepEqual(h.calls[0][1].replacement, {
    id: "new",
    displayName: "Old model",
    metadata: declaredMetadata(),
  });
});
test("a changed image input alone is one replace of the same model", async () => {
  const h = harness();
  Object.assign(h.input, {
    nextModelId: "old",
    imageInput: false,
    protocol: h.source.protocol,
    endpoint: h.source.normalizedBaseUrl,
    apiKey: "",
  });
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    h.refresh,
    h.input,
  );
  assert.equal(result.accepted, true);
  assert.deepEqual(result.applied, ["image_input"]);
  assert.equal(h.calls.length, 1);
  const expected = declaredMetadata();
  expected.capabilities.imageInput = false;
  assert.deepEqual(h.calls[0][1].replacement, {
    id: "old",
    displayName: "Old model",
    metadata: expected,
  });
});
test("a declaration Host did not take is reviewed, not written again", async () => {
  const h = harness({ keepDeclaration: true });
  Object.assign(h.input, {
    imageInput: null,
    protocol: h.source.protocol,
    endpoint: h.source.normalizedBaseUrl,
    apiKey: "",
  });
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    h.refresh,
    h.input,
  );
  assert.equal(result.accepted, false);
  assert.equal(result.reviewRequired, true);
  assert.equal(h.calls.length, 1);
});
test("an image input declaration changes nothing else", () => {
  const expected = emptyModelMetadata();
  expected.capabilities.imageInput = true;
  assert.deepEqual(declareImageInput(undefined, true), expected);
  const base = declaredMetadata();
  const declared = declareImageInput(base, null);
  assert.equal(base.capabilities.imageInput, true);
  base.capabilities.imageInput = null;
  assert.deepEqual(declared, base);
});
test("endpoint validation rejects inputs that cannot reach a supported Host request path", () => {
  for (const address of [
    "not a url",
    "https://example.com/v1/responses?",
    "https://example.com/v1/responses#",
    "https://@example.com/v1/responses",
    "https://user:pass@example.com/v1/responses",
    "https://example.com/v1/responses?api_key=x",
    "https://example.com/v1/responses#fragment",
    "https://example.com/v1/responses/",
    "https://example.com/v1",
    "http://remote.example/v1/responses",
    "https://example.com/a b/responses",
  ])
    assert.ok(inspectModelEndpoint(address).issue, address);
  for (const address of [
    "http://localhost:8080/v1/responses",
    "http://127.0.0.1:8080/v1/messages",
    "http://[::1]:8080/chat/completions",
  ])
    assert.equal(inspectModelEndpoint(address).issue, null, address);
  assert.deepEqual(inspectModelEndpoint("https://example.com"), {
    protocol: null,
    root: true,
    issue: null,
  });
});
test("a key that empties the current view does not end the edit as uncertain", async () => {
  const h = harness();
  let emptied = false;
  // Saving a key nothing knew advances the security epoch, which empties the
  // current view until it is read again.
  const refresh = async () => {
    if (h.calls.at(-1)?.[0] === "api_key" && !emptied) {
      emptied = true;
      return null;
    }
    return h.refresh();
  };
  const result = await editCustomModel(
    h.client,
    structuredClone(h.models),
    refresh,
    h.input,
  );
  assert.equal(result.accepted, true);
  assert.deepEqual(result.applied, ["address", "api_key", "model_id"]);
  // A view that stays away is uncertain, and nothing is written again.
  const gone = harness();
  const missing = await editCustomModel(
    gone.client,
    structuredClone(gone.models),
    async () => null,
    gone.input,
  );
  assert.equal(missing.accepted, false);
  assert.equal(missing.reviewRequired, true);
  assert.deepEqual(
    gone.calls.map((c) => c[0]),
    ["address"],
  );
});
