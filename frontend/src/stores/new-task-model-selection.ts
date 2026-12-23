import type {
  BuiltinProviderId,
  ModelMetadata,
  ModelRef,
  ModelsView,
  NewTaskModelSelectionIntent,
  ReasoningEffortChoice,
  VipLock,
} from "../contracts/contracts.ts";
import type { I18nValue } from "../i18n/context.ts";

/**
 * The vendor mark of a model option: an official model's catalog family, or
 * the builtin provider of a custom source. Every value is one BrandIcon can
 * draw; the typecheck holds it to that where the options reach BrandIcon.
 */
export type ModelVendor =
  | BuiltinProviderId
  | "qwen"
  | "claude"
  | "gemini"
  | "metask"
  | "mimo"
  | "deepseek"
  | "doubao"
  | "glm"
  | "kimi"
  | "minimax"
  | "hunyuan"
  | "openai"
  | "custom";

export type NewTaskModelOption = {
  selectionId: string;
  modelRef: ModelRef;
  sourceGeneration: string;
  catalogGeneration: string;
  displayName: string;
  menuLabel?: string;
  vendor: ModelVendor;
  group?: "custom";
  metadata: ModelMetadata | null;
  /** Host's effort choice for a Metask model; null for any other. */
  reasoningEffort: ReasoningEffortChoice | null;
  /** Why the account may not use a Metask model yet; null for any other. */
  vipLock: VipLock | null;
};

export type NewTaskModelSelectionState = {
  editable: boolean;
  valid: boolean;
  options: NewTaskModelOption[];
  selectedModelId: string;
  selectedModelLabel: string;
  /** Why the selected model, still in the catalog, is not valid. */
  vipLock: VipLock | null;
  intent: NewTaskModelSelectionIntent | null;
};

/** Presentation only, for the official catalog; never infer a custom source's vendor. */
function catalogModelVendor(modelId: string): ModelVendor {
  const family = modelId.toLowerCase().split("-", 1)[0];
  if (/^qwen(?:\d+(?:\.\d+)*)?$/.test(family)) return "qwen";

  switch (family) {
    case "claude":
    case "gemini":
    case "mimo":
    case "deepseek":
    case "doubao":
    case "glm":
    case "kimi":
    case "minimax":
    case "hunyuan":
      return family;
    case "gpt":
      return "openai";
    case "metadlm":
      return "metask";
    case "hy3":
    case "hy4":
      return "hunyuan";
    default:
      return "custom";
  }
}

export function newTaskModelSelectionState(
  models: ModelsView,
  requested: ModelRef | null,
): NewTaskModelSelectionState {
  const selected = requested ?? models.defaultSelection;
  const options = [...models.providers, ...models.customProviders].flatMap(
    (provider) =>
      readyModelOptions(models, provider.id).map((option) => ({
        ...option,
        group: provider.id === "metask" ? undefined : ("custom" as const),
      })),
  );
  const metask = models.providers.find((provider) => provider.id === "metask");
  const restoringMetaskPreference =
    requested === null && selected?.sourceId === "metask";
  const preferredName = restoringMetaskPreference
    ? models.defaultSelectionDisplayName
    : null;
  const preferredModels =
    preferredName === null
      ? []
      : (metask?.models.filter(
          (model) => model.displayName === preferredName,
        ) ?? []);
  const target = !restoringMetaskPreference
    ? selected
    : preferredModels.length === 1
      ? { sourceId: "metask", modelId: preferredModels[0].id }
      : null;
  const selectedOption = options.find(
    (option) =>
      option.modelRef.sourceId === target?.sourceId &&
      option.modelRef.modelId === target?.modelId,
  );
  const vipLock = selectedOption?.vipLock ?? null;
  const valid = selectedOption != null && vipLock === null;
  const intent =
    selectedOption && valid
      ? {
          targetModelRef: selectedOption.modelRef,
          expectedSourceGeneration: selectedOption.sourceGeneration,
          expectedCatalogGeneration: selectedOption.catalogGeneration,
        }
      : null;
  return {
    editable: options.length !== 0,
    valid,
    options,
    selectedModelId: target ? modelOptionId(target) : "",
    selectedModelLabel: restoringMetaskPreference
      ? (preferredName ?? selected.modelId)
      : selected
        ? modelDisplayLabel(models, selected)
        : "",
    vipLock,
    intent,
  };
}

/** Why a model above the account's VIP level cannot be chosen, as the menus say it. */
export function vipLockText(lock: VipLock, t: I18nValue["t"]): string {
  return lock.minLevel === null
    ? t("model_picker.vip_locked")
    : t("model_picker.vip_from", { level: String(lock.minLevel) });
}

export function modelOptionId(model: ModelRef): string {
  return JSON.stringify([model.sourceId, model.modelId]);
}

export function modelDisplayLabel(models: ModelsView, model: ModelRef): string {
  const provider =
    models.providers.find((candidate) => candidate.id === model.sourceId) ??
    models.customProviders.find((candidate) => candidate.id === model.sourceId);
  return (
    provider?.models.find((candidate) => candidate.id === model.modelId)
      ?.displayName || model.modelId
  );
}

export function readyModelOptions(
  models: ModelsView,
  sourceId: string | null,
): NewTaskModelOption[] {
  if (sourceId === null) return [];
  // Only a Custom Provider stands on the Models store; Metask answers by its
  // own catalog alone.
  if (sourceId !== "metask" && models.persistenceHealth !== "ready") return [];
  const authority = resolveAuthority(models, sourceId);
  if (!authority) return [];
  const labelCounts = new Map<string, number>();
  if (sourceId === "metask") {
    for (const { displayName } of authority.options) {
      labelCounts.set(displayName, (labelCounts.get(displayName) ?? 0) + 1);
    }
  }
  return authority.options.map((option) => {
    const modelRef = { sourceId, modelId: option.selectionId };
    return {
      ...option,
      menuLabel:
        (labelCounts.get(option.displayName) ?? 0) > 1
          ? `${option.displayName} (${modelRef.modelId})`
          : undefined,
      modelRef,
      selectionId: modelOptionId(modelRef),
      sourceGeneration: authority.sourceGeneration,
      catalogGeneration: authority.catalogGeneration,
    };
  });
}

function resolveAuthority(models: ModelsView, sourceId: string) {
  if (sourceId === "metask") {
    const provider = models.providers.find(
      (candidate) => candidate.id === "metask",
    );
    if (
      !provider ||
      provider.catalogState !== "ready" ||
      provider.sourceGeneration === "0" ||
      provider.catalogGeneration === "0"
    )
      return null;
    return {
      sourceId,
      sourceGeneration: provider.sourceGeneration,
      catalogGeneration: provider.catalogGeneration,
      options: provider.models.map((model) => ({
        selectionId: model.id,
        displayName: model.displayName || model.id,
        metadata: model.metadata,
        reasoningEffort: model.reasoningEffort,
        vipLock: model.vipLock,
        vendor: catalogModelVendor(model.id),
      })),
    };
  }

  const provider = models.customProviders.find(
    (candidate) => candidate.id === sourceId,
  );
  if (
    !provider ||
    provider.state !== "ready" ||
    provider.credentialStatus !== "ready" ||
    !provider.enabled ||
    provider.sourceGeneration === "0" ||
    provider.catalogGeneration === "0"
  )
    return null;
  return {
    sourceId,
    sourceGeneration: provider.sourceGeneration,
    catalogGeneration: provider.catalogGeneration,
    options: provider.models
      .filter((model) => model.ready)
      .map((model) => ({
        selectionId: model.id,
        displayName: model.displayName || model.id,
        metadata: model.metadata,
        reasoningEffort: null,
        vipLock: null,
        vendor: provider.builtinProviderId ?? ("custom" as const),
      })),
  };
}
