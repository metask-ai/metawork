import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";

import { createServer } from "vite";

const vite = await createServer({
  root: join(process.cwd(), "frontend"),
  appType: "custom",
  logLevel: "silent",
  server: { middlewareMode: true },
});

const { taskModelSelectionState, taskModelSelectionPolicy } =
  await vite.ssrLoadModule("/src/features/composer/task-model-selection.ts");
const { newTaskModelSelectionState, modelOptionId } = await vite.ssrLoadModule(
  "/src/stores/new-task-model-selection.ts",
);

test.after(async () => {
  await vite.close();
});

function task(modelSelectionAvailability) {
  return { modelSelectionAvailability };
}

test("Host availability is the only Renderer model-selection authority", () => {
  assert.deepEqual(taskModelSelectionPolicy(task("available")), {
    showsSelector: true,
    selectable: true,
    pending: false,
  });
  assert.deepEqual(taskModelSelectionPolicy(task("catalog_loading")), {
    showsSelector: true,
    selectable: false,
    pending: true,
  });
  assert.deepEqual(taskModelSelectionPolicy(task("catalog_unavailable")), {
    showsSelector: true,
    selectable: false,
    pending: false,
  });
});

test("Host lifecycle restrictions keep unavailable Tasks read-only", () => {
  assert.deepEqual(taskModelSelectionPolicy(task("task_unavailable")), {
    showsSelector: false,
    selectable: false,
    pending: false,
  });
  assert.deepEqual(taskModelSelectionPolicy(null), {
    showsSelector: false,
    selectable: false,
    pending: false,
  });
});

test("busy Tasks can select the next model but an unknown save waits for Host recovery", () => {
  const value = {
    modelSelectionAvailability: "available",
    activeOperation: { kind: "run", id: "7" },
    modelIntent: {
      modelRef: { sourceId: "provider-b", modelId: "model" },
      selectionRevision: "2",
      state: "committed",
    },
  };
  assert.equal(taskModelSelectionPolicy(value).selectable, true);
  value.modelIntent.state = "outcome_unknown";
  assert.deepEqual(taskModelSelectionPolicy(value), {
    showsSelector: true,
    selectable: false,
    pending: true,
  });
});

function modelsWithCustomSource() {
  const { models } = JSON.parse(
    readFileSync(
      "frontend/src/contracts/__fixtures__/app-snapshot.fixture",
      "utf8",
    ),
  );
  const model = models.providers[0].models[0];
  models.customProviders = [
    {
      id: "other",
      enabled: true,
      state: "ready",
      credentialStatus: "ready",
      sourceGeneration: "7",
      catalogGeneration: "8",
      protocol: "openai_responses",
      models: [{ ...model, ready: true }],
    },
  ];
  return models;
}

test("an existing Task sees newly added sources without changing its selection", () => {
  const models = modelsWithCustomSource();
  const [original] = models.customProviders;
  const modelId = original.models[0].id;
  const current = { sourceId: original.id, modelId };
  const existing = { ...task("available"), modelIntent: { modelRef: current } };
  const before = taskModelSelectionState(
    existing,
    newTaskModelSelectionState(models, null).options,
  );
  assert.equal(before.options.length, 2);
  models.customProviders.push({
    ...original,
    id: "added",
    sourceGeneration: "9",
    catalogGeneration: "10",
  });
  const draft = newTaskModelSelectionState(models, {
    sourceId: "added",
    modelId,
  });
  const after = taskModelSelectionState(existing, draft.options);
  assert.deepEqual(
    after.options.map(({ modelRef, group }) => [modelRef.sourceId, group]),
    [
      ["metask", undefined],
      ["other", "custom"],
      ["added", "custom"],
    ],
  );
  assert.equal(after.selectedModelId, before.selectedModelId);
  assert.equal(after.selectedModelId, modelOptionId(current));
  assert.notEqual(after.selectedModelId, draft.selectedModelId);
  assert.equal(
    new Set(after.options.map((option) => option.selectionId)).size,
    3,
  );
  const added = after.options[2];
  assert.equal(added.sourceGeneration, "9");
  assert.equal(added.catalogGeneration, "10");
  assert.equal(
    taskModelSelectionState(task("available"), draft.options).selectedModelId,
    "",
  );
  assert.deepEqual(
    taskModelSelectionState(task("task_unavailable"), draft.options).options,
    [],
  );
});

test("a Task's own model shows the Task's effort, and the others what they start at", () => {
  const models = modelsWithCustomSource();
  const [model] = models.providers[0].models;
  const efforts = ["low", "high", "max"];
  models.providers[0].models = [
    { ...model, id: "kimi", reasoningEffort: { efforts, selected: "max" } },
    { ...model, id: "glm", reasoningEffort: { efforts, selected: "high" } },
    { ...model, id: "plain", reasoningEffort: null },
  ];
  const { options } = newTaskModelSelectionState(models, null);
  const shown = (modelId, reasoningEffort) =>
    Object.fromEntries(
      taskModelSelectionState(
        {
          ...task("available"),
          modelIntent: { modelRef: { sourceId: "metask", modelId } },
          reasoningEffort,
        },
        options,
      )
        .options.filter((option) => option.modelRef.sourceId === "metask")
        .map((option) => [
          option.modelRef.modelId,
          option.reasoningEffort?.selected ?? null,
        ]),
    );
  assert.deepEqual(shown("kimi", "low"), {
    kimi: "low",
    glm: "high",
    plain: null,
  });
  assert.deepEqual(shown("glm", "low"), {
    kimi: "max",
    glm: "low",
    plain: null,
  });
  // A model that offers none has none to show.
  assert.deepEqual(shown("plain", null), {
    kimi: "max",
    glm: "high",
    plain: null,
  });
  // The draft's own options stay as they were.
  assert.equal(
    options.find((option) => option.modelRef.modelId === "kimi").reasoningEffort
      .selected,
    "max",
  );
});

test("Task model candidates agree with the Host availability fixture", () => {
  const cases = JSON.parse(
    readFileSync(
      "frontend/src/contracts/__fixtures__/task-model-menu.fixture",
      "utf8",
    ),
  );
  for (const entry of cases) {
    const models = modelsWithCustomSource();
    models.persistenceHealth = entry.persistenceHealth;
    models.providers[0].catalogState = entry.metaskCatalog;
    const [custom] = models.customProviders;
    custom.enabled = entry.customEnabled;
    custom.state = entry.customState;
    custom.models[0].ready = custom.state === "ready";
    const draft = newTaskModelSelectionState(models, null);
    for (const sourceId of ["metask", "other", "removed", null]) {
      const modelRef = sourceId && { sourceId, modelId: custom.models[0].id };
      const state = taskModelSelectionState(
        { ...task(entry.availability), modelIntent: modelRef && { modelRef } },
        draft.options,
      );
      const context = JSON.stringify({ sourceId, ...entry });
      assert.deepEqual(
        state.options.map((option) => option.modelRef.sourceId),
        entry.menuSources,
        context,
      );
      assert.equal(
        state.selectedModelId,
        modelRef ? modelOptionId(modelRef) : "",
        context,
      );
      assert.equal(state.selectable, state.options.length !== 0, context);
      assert.equal(
        state.pending,
        entry.availability === "catalog_loading",
        context,
      );
    }
  }
});
