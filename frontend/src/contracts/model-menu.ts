import {
  arrayValue,
  enumValue,
  fail,
  object,
  positiveU64WireId,
  stringValue,
} from "./wire-codec.ts";

/** How busy the gateway says a Metask model is; `ModelLoadLevel` in the Host. */
export const modelLoadLevels = [
  "normal",
  "busy",
  "congested",
  "recovering",
  "unavailable",
] as const;
export type ModelLoadLevel = (typeof modelLoadLevels)[number];

/**
 * The Host's answer to one read of the model menu. A model the gateway said
 * nothing usable about is not among `models`.
 */
export type ModelMenuRead<T> = {
  requestId: string;
  state: "ready" | "superseded" | "unavailable";
  models: T[];
};
export type ModelLoad = { modelId: string; level: ModelLoadLevel };
/** How fast a Metask model uses up quota now, as the gateway gives it. */
export type ModelRatio = { modelId: string; ratio: number };

function decodeMenuRead<T>(
  value: unknown,
  decodeModel: (item: unknown, path: string) => T,
): ModelMenuRead<T> {
  const item = object(value, "$", ["requestId", "state", "models"]);
  return {
    requestId: positiveU64WireId(item.requestId, "$.requestId"),
    state: enumValue(item.state, "$.state", [
      "ready",
      "superseded",
      "unavailable",
    ] as const),
    models: arrayValue(item.models, "$.models", decodeModel),
  };
}

export function decodeModelLoad(value: unknown): ModelMenuRead<ModelLoad> {
  return decodeMenuRead(value, (entry, path) => {
    const model = object(entry, path, ["modelId", "level"]);
    return {
      modelId: stringValue(model.modelId, `${path}.modelId`),
      level: enumValue(model.level, `${path}.level`, modelLoadLevels),
    };
  });
}

function ratioValue(value: unknown, path: string) {
  if (typeof value !== "number" || !Number.isFinite(value) || value <= 0)
    fail(path, "expected finite positive number");
  return value;
}

export function decodeModelRatios(value: unknown): ModelMenuRead<ModelRatio> {
  return decodeMenuRead(value, (entry, path) => {
    const model = object(entry, path, ["modelId", "ratio"]);
    return {
      modelId: stringValue(model.modelId, `${path}.modelId`),
      ratio: ratioValue(model.ratio, `${path}.ratio`),
    };
  });
}
