import {
  booleanValue,
  enumValue,
  object,
  numberValue,
  positiveNumber,
  stringValue,
  fail,
} from "./wire-codec.ts";

const phases = [
  "not_installed",
  "downloading",
  "verifying",
  "installing",
  "ready",
  "cancelled",
  "failed",
  "repair_required",
] as const;
const failures = [
  "network",
  "checksum",
  "archive",
  "no_space",
  "storage",
  "imports",
  "signature",
] as const;
export type ComponentAction = "install" | "reinstall" | "repair" | "cancel";
export function decodeOfficeComponent(raw: unknown) {
  const item = object(raw, "$", [
    "phase",
    "reason",
    "revision",
    "version",
    "python",
    "bytes",
    "installedBytes",
    "received",
  ]);
  const bytes = positiveNumber(item.bytes, "$.bytes");
  const received = numberValue(item.received, "$.received");
  if (received < 0 || received > bytes) fail("$.received", "out of range");
  return {
    phase: enumValue(item.phase, "$.phase", phases),
    reason:
      item.reason === null
        ? null
        : enumValue(item.reason, "$.reason", failures),
    revision: positiveNumber(item.revision, "$.revision"),
    version: stringValue(item.version, "$.version"),
    python: stringValue(item.python, "$.python"),
    bytes,
    received,
    installedBytes: positiveNumber(item.installedBytes, "$.installedBytes"),
  };
}
export type OfficeComponentView = ReturnType<typeof decodeOfficeComponent>;

export function decodeComponentChange(raw: unknown) {
  return booleanValue(object(raw, "$", ["accepted"]).accepted, "$.accepted");
}

export type OfficeTaskAction =
  Exclude<ComponentAction, "reinstall"> | "decline" | "continue";
export function decodeOfficeTaskCard(raw: unknown) {
  if (raw === null) return null;
  const item = object(raw, "$", ["requestId", "component", "canContinue"]);
  return {
    requestId: stringValue(item.requestId, "$.requestId"),
    component: decodeOfficeComponent(item.component),
    canContinue: booleanValue(item.canContinue, "$.canContinue"),
  };
}
export type OfficeTaskRequest = NonNullable<
  ReturnType<typeof decodeOfficeTaskCard>
>;
