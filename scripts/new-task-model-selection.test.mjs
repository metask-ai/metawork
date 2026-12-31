import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

import {
  modelDisplayLabel,
  modelOptionId,
  readyModelOptions,
  newTaskModelSelectionState,
} from "../frontend/src/stores/new-task-model-selection.ts";

const composerSource = readFileSync(
  new URL(
    "../frontend/src/features/composer/TaskComposer.tsx",
    import.meta.url,
  ),
  "utf8",
);

const metadata = {
  maxInputTokens: null,
  maxOutputTokens: null,
  capabilities: {
    textInput: null,
    audioInput: null,
    videoInput: null,
    output: {
      text: null,
      image: null,
      audio: null,
      video: null,
      embedding: null,
    },
    imageInput: null,
    pdfInput: null,
    batch: null,
    citations: null,
    codeExecution: null,
    structuredOutputs: null,
    thinking: { supported: null, adaptive: null, enabled: null },
    effort: {
      supported: null,
      low: null,
      medium: null,
      high: null,
      max: null,
    },
    contextManagement: {
      supported: null,
      clearThinking20251015: null,
      clearToolUses20250919: null,
      compact20260112: null,
    },
  },
};

function metaskModels() {
  return {
    availability: "ready",
    persistenceHealth: "ready",
    providers: [
      {
        id: "metask",
        displayName: "Metask",
        catalogState: "ready",
        sourceGeneration: "7",
        catalogGeneration: "11",
        models: [
          { id: "model-1", displayName: "Model one", metadata },
          { id: "model-2", displayName: "Model two", metadata },
        ],
      },
    ],
    defaultSelection: { sourceId: "metask", modelId: "model-1" },
    defaultSelectionDisplayName: "Model one",
    customProviders: [],
  };
}

test("a new Task resolves its starting preference into an explicit source-qualified target", () => {
  const state = newTaskModelSelectionState(metaskModels(), null);

  assert.equal(state.editable, true);
  assert.equal(state.valid, true);
  assert.equal(
    state.selectedModelId,
    modelOptionId({ sourceId: "metask", modelId: "model-1" }),
  );
  assert.equal(state.selectedModelLabel, "Model one");
  assert.deepEqual(state.intent, {
    targetModelRef: { sourceId: "metask", modelId: "model-1" },
    expectedSourceGeneration: "7",
    expectedCatalogGeneration: "11",
  });
  assert.ok(state.options.every((option) => option.vendor === "custom"));
  assert.deepEqual(
    state.options.map((option) => option.selectionId),
    ["model-1", "model-2"].map((modelId) =>
      modelOptionId({ sourceId: "metask", modelId }),
    ),
  );
});

test("a selected model the account's level locks stays selected, with its reason and no target", () => {
  const models = metaskModels();
  models.providers[0].models[0].vipLock = { minLevel: 3 };
  for (const requested of [null, { sourceId: "metask", modelId: "model-1" }]) {
    const state = newTaskModelSelectionState(models, requested);
    assert.equal(state.selectedModelLabel, "Model one");
    assert.equal(
      state.selectedModelId,
      modelOptionId({ sourceId: "metask", modelId: "model-1" }),
    );
    assert.equal(state.valid, false);
    assert.equal(state.intent, null);
    assert.deepEqual(state.vipLock, { minLevel: 3 });
    // The menu stays open to every model, in the catalog's order.
    assert.equal(state.editable, true);
    assert.deepEqual(
      state.options.map((option) => [option.displayName, option.vipLock]),
      [
        ["Model one", { minLevel: 3 }],
        ["Model two", undefined],
      ],
    );
  }
  // The next catalog opens it, and the same choice is good again.
  models.providers[0].models[0].vipLock = null;
  const opened = newTaskModelSelectionState(models, null);
  assert.equal(opened.valid, true);
  assert.equal(opened.vipLock, null);
  assert.equal(opened.intent.targetModelRef.modelId, "model-1");
});

test("a saved Metask display name selects the current ID and generations", () => {
  const models = metaskModels();
  models.defaultSelectionDisplayName = "Model one";
  models.providers[0].models[0].id = "model-1-new-upstream";
  const state = newTaskModelSelectionState(models, null);
  assert.equal(state.selectedModelLabel, "Model one");
  assert.equal(
    state.selectedModelId,
    modelOptionId(state.intent.targetModelRef),
  );
  assert.deepEqual(state.intent, {
    targetModelRef: { sourceId: "metask", modelId: "model-1-new-upstream" },
    expectedSourceGeneration: "7",
    expectedCatalogGeneration: "11",
  });
});

test("Metask preference requires a unique name even if the saved ID still exists", () => {
  const models = metaskModels();
  models.defaultSelectionDisplayName = "Model one";
  const [first, second] = models.providers[0].models;
  second.displayName = first.displayName;
  let state = newTaskModelSelectionState(models, null);
  assert.equal(state.intent, null);
  assert.equal(state.selectedModelId, "");
  assert.deepEqual(
    state.options.map((option) => option.menuLabel),
    ["Model one (model-1)", "Model one (model-2)"],
  );
  const requested = { sourceId: "metask", modelId: second.id };
  assert.deepEqual(
    newTaskModelSelectionState(models, requested).intent.targetModelRef,
    requested,
  );

  first.displayName = "New name";
  second.displayName = "Another name";
  state = newTaskModelSelectionState(models, null);
  assert.equal(state.intent, null);
  assert.equal(state.selectedModelLabel, "Model one");
});

test("a Metask preference without a saved display name requires selection", () => {
  const models = metaskModels();
  models.defaultSelectionDisplayName = null;
  models.defaultSelection.modelId = "glm-5.3-flash";
  models.providers[0].models[0] = {
    id: "glm-5.3-flash-ksyun",
    displayName: "glm-5.3-flash",
    metadata,
  };
  const state = newTaskModelSelectionState(models, null);
  assert.equal(state.intent, null);
  assert.equal(state.selectedModelId, "");

  models.providers[0].models[0].id = "glm-5.3-flash";
  assert.equal(newTaskModelSelectionState(models, null).intent, null);
});

test("official catalog icons identify model families without changing model authority", () => {
  const models = metaskModels();
  const ids = [
    "DeepSeek-V4.1-Flash-1017",
    "doubao-seed-test",
    "glm-5.3",
    "glm-5.3-flash",
    "kimi-k3.1-pro",
    "MiniMax-M3",
    "Hy4-preview",
    "hy3",
    "hunyuan-turbos-latest",
    "qwen-max",
    "Qwen3.8-Flash",
    "Qwen3.8-Max",
    "Qwen3.8-Omni-Flash",
    "Qwen4-Max",
    "claude-example",
    "Claude-example",
    "gpt-example",
    "GPT-example",
    "gemini-example",
    "Gemini-example",
    "mimo-example",
    "MiMo-example",
    "MetaDlm-35B-A3B",
    "metadlm",
    "metadlmother-model",
    "my-claude-model",
    "gptx-model",
    "qwen4other-model",
    "unrecognized-model",
    "my-deepseek-model",
  ];
  models.providers[0].models = ids.map((id) => ({
    id,
    displayName: "DeepSeek display alias",
    metadata,
  }));
  const options = readyModelOptions(models, "metask");
  assert.deepEqual(
    options.map((option) => option.vendor),
    [
      "deepseek",
      "doubao",
      "glm",
      "glm",
      "kimi",
      "minimax",
      "hunyuan",
      "hunyuan",
      "hunyuan",
      "qwen",
      "qwen",
      "qwen",
      "qwen",
      "qwen",
      "claude",
      "claude",
      "openai",
      "openai",
      "gemini",
      "gemini",
      "mimo",
      "mimo",
      "metask",
      "metask",
      "custom",
      "custom",
      "custom",
      "custom",
      "custom",
      "custom",
    ],
  );
  assert.deepEqual(
    options.map((option) => option.modelRef),
    ids.map((modelId) => ({ sourceId: "metask", modelId })),
  );
  assert.ok(options.every((option) => option.metadata === metadata));
});

test("custom endpoints never infer brands from model ids and builtin presets keep their vendor", () => {
  const models = metaskModels();
  const source = {
    id: "custom-source",
    builtinProviderId: null,
    displayName: "DeepSeek",
    state: "ready",
    credentialStatus: "ready",
    enabled: true,
    sourceGeneration: "7",
    catalogGeneration: "11",
    models: [
      "deepseek-chat",
      "glm-5.3-flash",
      "kimi-k3.1-pro",
      "minimax-m3",
      "hy4",
      "Qwen4-Max",
      "MetaDlm-35B-A3B",
    ].map((id) => ({ id, displayName: id, metadata, ready: true })),
  };
  models.customProviders = [
    source,
    { ...source, id: "preset-source", builtinProviderId: "kimi" },
  ];
  assert.ok(
    readyModelOptions(models, source.id).every(
      (option) => option.vendor === "custom",
    ),
  );
  assert.ok(
    readyModelOptions(models, "preset-source").every(
      (option) => option.vendor === "kimi",
    ),
  );
});

test("the New task Composer consumes editable draft model state", () => {
  assert.match(
    composerSource,
    /modelEditable=\{\s*newTaskDraftActive\s*\?\s*newTaskModelState\.editable/,
  );
  assert.match(
    composerSource,
    /if \(newTaskDraftActive\) \{[\s\S]*setNewTaskRequestedModel\(option\.modelRef\)/,
  );
  assert.doesNotMatch(
    composerSource,
    /modelEditable=\{!newTaskDraftActive && taskModelPolicy\.showsSelector\}/,
  );
});

test("a new Task model override is source-qualified and does not mutate the default", () => {
  const models = metaskModels();
  const originalDefault = structuredClone(models.defaultSelection);
  const requested = { sourceId: "metask", modelId: "model-2" };
  const state = newTaskModelSelectionState(models, requested);

  assert.equal(state.selectedModelId, modelOptionId(requested));
  assert.deepEqual(state.intent, {
    targetModelRef: requested,
    expectedSourceGeneration: "7",
    expectedCatalogGeneration: "11",
  });
  assert.deepEqual(models.defaultSelection, originalDefault);
});

test("a catalog change invalidates a draft model instead of silently falling back", () => {
  const state = newTaskModelSelectionState(metaskModels(), {
    sourceId: "metask",
    modelId: "removed-model",
  });

  assert.equal(state.editable, true);
  assert.equal(state.valid, false);
  assert.equal(state.intent, null);
  assert.equal(state.selectedModelLabel, "removed-model");
  assert.equal(
    state.selectedModelId,
    modelOptionId({ sourceId: "metask", modelId: "removed-model" }),
  );
});

test("model labels show only the model name even when a catalog or source is unavailable", () => {
  const models = metaskModels();
  models.availability = "unavailable";
  models.providers[0].catalogState = "failed";
  assert.equal(
    modelDisplayLabel(models, { sourceId: "metask", modelId: "model-2" }),
    "Model two",
  );
  assert.equal(
    modelDisplayLabel(models, {
      sourceId: "removed-provider",
      modelId: "same-model",
    }),
    "same-model",
  );
});

test("a ready custom source can select another model for only the new Task", () => {
  const models = {
    availability: "ready",
    persistenceHealth: "ready",
    providers: [],
    defaultSelection: { sourceId: "provider-1", modelId: "custom-1" },
    defaultSelectionDisplayName: null,
    customProviders: [
      {
        id: "provider-1",
        state: "ready",
        credentialStatus: "ready",
        enabled: true,
        sourceGeneration: "23",
        catalogGeneration: "29",
        models: [
          {
            id: "custom-1",
            displayName: "Custom one",
            metadata,
            ready: true,
          },
          {
            id: "custom-2",
            displayName: "Custom two",
            metadata,
            ready: true,
          },
        ],
      },
    ],
  };
  const requested = { sourceId: "provider-1", modelId: "custom-2" };
  const state = newTaskModelSelectionState(models, requested);

  assert.equal(state.editable, true);
  assert.equal(state.selectedModelLabel, "Custom two");
  assert.deepEqual(state.intent, {
    targetModelRef: requested,
    expectedSourceGeneration: "23",
    expectedCatalogGeneration: "29",
  });
});

test("explicit choices survive a cleared starting preference", () => {
  const models = metaskModels();
  const requested = { sourceId: "metask", modelId: "model-2" };
  const state = newTaskModelSelectionState(models, requested);
  assert.equal(state.editable, true);
  assert.equal(state.valid, true);
  assert.deepEqual(state.intent.targetModelRef, requested);
  models.defaultSelection = null;
  const changedDefault = newTaskModelSelectionState(models, requested);
  assert.deepEqual(changedDefault.intent.targetModelRef, requested);
});

test("identical model ids from different connections remain distinct and invalid choices do not fall back", () => {
  const models = metaskModels();
  models.customProviders = [
    {
      id: "another-source",
      displayName: "Other",
      state: "ready",
      credentialStatus: "ready",
      enabled: true,
      sourceGeneration: "23",
      catalogGeneration: "29",
      models: [
        { id: "model-1", displayName: "Model one", metadata, ready: true },
      ],
    },
  ];
  const requested = { sourceId: "another-source", modelId: "model-1" };
  const state = newTaskModelSelectionState(models, requested);
  assert.equal(state.options.length, 3);
  assert.deepEqual(
    state.options.map((option) => option.modelRef),
    [
      models.defaultSelection,
      { sourceId: "metask", modelId: "model-2" },
      requested,
    ],
  );
  assert.equal(
    new Set(state.options.map((option) => option.selectionId)).size,
    3,
  );
  assert.deepEqual(
    state.options.map((option) => option.group),
    [undefined, undefined, "custom"],
  );
  assert.equal(state.selectedModelLabel, "Model one");
  assert.deepEqual(state.intent, {
    targetModelRef: requested,
    expectedSourceGeneration: "23",
    expectedCatalogGeneration: "29",
  });
  models.customProviders[0].enabled = false;
  const unavailable = newTaskModelSelectionState(models, requested);
  assert.equal(unavailable.valid, false);
  assert.equal(unavailable.selectedModelId, modelOptionId(requested));
  assert.equal(unavailable.intent, null);
  assert.deepEqual(
    unavailable.options.map((option) => option.modelRef.sourceId),
    ["metask", "metask"],
  );
  assert.equal(unavailable.selectedModelLabel, "Model one");
  assert.deepEqual(
    readyModelOptions(models, "metask").map(
      (option) => option.modelRef.sourceId,
    ),
    ["metask", "metask"],
  );
});

test("a new Task lists all ready Providers regardless of the default or draft source", () => {
  const models = metaskModels();
  models.customProviders = [
    {
      id: "cc",
      displayName: "cc",
      state: "ready",
      credentialStatus: "ready",
      enabled: true,
      sourceGeneration: "23",
      catalogGeneration: "29",
      models: [{ id: "gpt-5.6-sol", displayName: "", metadata, ready: true }],
    },
  ];
  const metask = newTaskModelSelectionState(models, null);
  assert.deepEqual(
    metask.options.map((option) => option.modelRef.sourceId),
    ["metask", "metask", "cc"],
  );
  assert.deepEqual(
    metask.options.map((option) => option.displayName),
    ["Model one", "Model two", "gpt-5.6-sol"],
  );
  models.defaultSelection = { sourceId: "cc", modelId: "gpt-5.6-sol" };
  const custom = newTaskModelSelectionState(models, null);
  assert.deepEqual(
    custom.options.map((option) => option.modelRef.sourceId),
    ["metask", "metask", "cc"],
  );
  assert.equal(custom.selectedModelLabel, "gpt-5.6-sol");
  assert.deepEqual(
    custom.options.map((option) => option.displayName),
    ["Model one", "Model two", "gpt-5.6-sol"],
  );
  const retainedDraft = newTaskModelSelectionState(models, {
    sourceId: "metask",
    modelId: "model-2",
  });
  assert.deepEqual(
    retainedDraft.options.map((option) => option.modelRef.sourceId),
    ["metask", "metask", "cc"],
  );
  models.providers[0].catalogState = "unavailable";
  assert.deepEqual(
    newTaskModelSelectionState(models, null).options.map(
      (option) => option.modelRef.sourceId,
    ),
    ["cc"],
  );
  models.defaultSelection = null;
  const unselected = newTaskModelSelectionState(models, null);
  assert.deepEqual(
    unselected.options.map((option) => option.modelRef.sourceId),
    ["cc"],
  );
  assert.equal(unselected.editable, true);
  assert.equal(unselected.valid, false);
  assert.equal(unselected.intent, null);
  assert.equal(unselected.selectedModelId, "");
  const chosen = newTaskModelSelectionState(models, {
    sourceId: "cc",
    modelId: "gpt-5.6-sol",
  });
  assert.equal(chosen.valid, true);
  assert.deepEqual(chosen.intent, {
    targetModelRef: { sourceId: "cc", modelId: "gpt-5.6-sol" },
    expectedSourceGeneration: "23",
    expectedCatalogGeneration: "29",
  });
  assert.deepEqual(readyModelOptions(models, null), []);
});

test("all-source discovery keeps Provider authority and per-model readiness checks", () => {
  const models = metaskModels();
  const provider = {
    id: "custom",
    displayName: "Custom",
    state: "ready",
    credentialStatus: "ready",
    enabled: true,
    sourceGeneration: "23",
    catalogGeneration: "29",
    models: [
      { id: "ready", displayName: "Ready", metadata, ready: true },
      { id: "untested", displayName: "Untested", metadata, ready: false },
    ],
  };
  for (const override of [
    { enabled: false },
    { credentialStatus: "missing" },
    { state: "configuring" },
    { sourceGeneration: "0" },
    { catalogGeneration: "0" },
  ]) {
    models.customProviders = [{ ...provider, ...override }];
    assert.deepEqual(
      newTaskModelSelectionState(models, null).options.map(
        (option) => option.modelRef.sourceId,
      ),
      ["metask", "metask"],
    );
  }
  models.customProviders = [
    provider,
    {
      ...provider,
      id: "other",
      displayName: "Other",
      builtinProviderId: "kimi",
    },
  ];
  assert.deepEqual(
    newTaskModelSelectionState(models, null).options.map(
      (option) => option.vendor,
    ),
    ["custom", "custom", "custom", "kimi"],
  );
  assert.deepEqual(
    newTaskModelSelectionState(models, null).options.map(
      (option) => option.modelRef,
    ),
    [
      { sourceId: "metask", modelId: "model-1" },
      { sourceId: "metask", modelId: "model-2" },
      { sourceId: "custom", modelId: "ready" },
      { sourceId: "other", modelId: "ready" },
    ],
  );
  // Only Custom Providers stand on the Models store.
  models.availability = "unavailable";
  models.persistenceHealth = "read_failed";
  assert.deepEqual(
    newTaskModelSelectionState(models, null).options.map(
      (option) => option.modelRef,
    ),
    [
      { sourceId: "metask", modelId: "model-1" },
      { sourceId: "metask", modelId: "model-2" },
    ],
  );
});
