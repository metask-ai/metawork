import { booleanValue, enumValue, object, record } from "./wire-codec.ts";

/**
 * Settings' memory switch as the Host reads it. Notes never come here: the
 * person reviews and changes them by telling MetaWork in a Task.
 */
export type MemorySwitch =
  { state: "unavailable" } | { state: "ready"; enabled: boolean };

export type MemorySettingsResult = {
  outcome: "saved" | "unavailable" | "failed";
};

export function decodeMemorySwitch(value: unknown): MemorySwitch {
  const state = enumValue(record(value, "$").state, "$.state", [
    "ready",
    "unavailable",
  ] as const);
  if (state === "unavailable") {
    object(value, "$", ["state"]);
    return { state };
  }
  const item = object(value, "$", ["state", "enabled"]);
  return { state, enabled: booleanValue(item.enabled, "$.enabled") };
}

export function decodeMemorySettingsResult(
  value: unknown,
): MemorySettingsResult {
  const item = object(value, "$", ["outcome"]);
  return {
    outcome: enumValue(item.outcome, "$.outcome", [
      "saved",
      "unavailable",
      "failed",
    ] as const),
  };
}
