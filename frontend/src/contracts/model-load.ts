import {
  arrayValue,
  enumValue,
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

/** A model the gateway said nothing usable about is not among `models`. */
export type ModelLoadResult = {
  requestId: string;
  state: "ready" | "superseded" | "unavailable";
  models: { modelId: string; level: ModelLoadLevel }[];
};

export function decodeModelLoad(value: unknown): ModelLoadResult {
  const item = object(value, "$", ["requestId", "state", "models"]);
  return {
    requestId: positiveU64WireId(item.requestId, "$.requestId"),
    state: enumValue(item.state, "$.state", [
      "ready",
      "superseded",
      "unavailable",
    ] as const),
    models: arrayValue(item.models, "$.models", (entry, path) => {
      const model = object(entry, path, ["modelId", "level"]);
      return {
        modelId: stringValue(model.modelId, `${path}.modelId`),
        level: enumValue(model.level, `${path}.level`, modelLoadLevels),
      };
    }),
  };
}
