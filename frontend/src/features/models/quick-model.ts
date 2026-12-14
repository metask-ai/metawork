import type {
  CustomProviderView,
  ModelsView,
  Protocol,
  BuiltinProviderId,
} from "../../contracts/contracts.ts";

export type TestTarget = Pick<
  CustomProviderView,
  "id" | "providerRevision" | "sourceGeneration" | "catalogGeneration"
> & { modelId: string };

/** Create returns no id. Only a single new, untested source in the
 * committed view with all submitted non-secret attributes can be tested. */
export function createdModelTarget(
  before: ModelsView,
  after: ModelsView,
  submitted: {
    provider: BuiltinProviderId | null;
    protocol: Protocol;
    endpoint: string;
    modelId: string;
  },
): TestTarget | null {
  const prior = new Set(before.customProviders.map((source) => source.id));
  const added = after.customProviders.filter((source) => !prior.has(source.id));
  if (after.customProviders.length !== prior.size + 1 || added.length !== 1)
    return null;
  const source = added[0];
  if (
    source.builtinProviderId !== submitted.provider ||
    source.protocol !== submitted.protocol ||
    new URL(source.normalizedBaseUrl).href !==
      new URL(submitted.endpoint).href ||
    source.models.length !== 1 ||
    source.models[0].id !== submitted.modelId ||
    source.models[0].ready ||
    source.models[0].testStatus !== "untested" ||
    !source.enabled ||
    source.credentialStatus !== "ready"
  )
    return null;
  const { id, providerRevision, sourceGeneration, catalogGeneration } = source;
  return {
    id,
    providerRevision,
    sourceGeneration,
    catalogGeneration,
    modelId: submitted.modelId,
  };
}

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
