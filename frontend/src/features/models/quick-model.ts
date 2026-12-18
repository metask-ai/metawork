import type { CreatedProvider, ModelsView } from "../../contracts/contracts.ts";

/** The model to test: on the source a create's receipt named. */
export type TestTarget = CreatedProvider & { modelId: string };

export function testedModel(models: ModelsView, target: TestTarget) {
  const source = models.customProviders.find(
    (provider) => provider.id === target.id,
  );
  if (
    !source ||
    !source.enabled ||
    source.credentialStatus !== "ready" ||
    source.providerRevision !== target.providerRevision ||
    source.sourceGeneration !== target.sourceGeneration ||
    source.catalogGeneration !== target.catalogGeneration
  )
    return null;
  return source.models.find((model) => model.id === target.modelId) ?? null;
}
