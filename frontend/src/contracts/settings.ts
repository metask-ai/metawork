import type { Locale } from "../platform/local-preferences.ts";
import { booleanValue, enumValue, object } from "./wire-codec.ts";

const locales = [
  "en-US",
  "zh-CN",
  "pseudo",
] as const satisfies readonly Locale[];

/**
 * The settings the user decides, as the Host keeps them. The Renderer stores
 * none of them; it reads them on each connection and changes them through
 * the Host.
 */
export type HostSettings = {
  /** Null follows the system's languages. */
  displayLanguage: Locale | null;
  automaticErrorReports: boolean;
  modelSetupIntroduced: boolean;
  /** False while the Host cannot record a change. */
  available: boolean;
};

/** One change; the Host takes exactly one field per update. */
export type SettingsChange =
  | { displayLanguage: Locale }
  | { automaticErrorReports: boolean }
  | { modelSetupIntroduced: boolean }
  /** What comes of it is in the snapshot: `newTasksNotShared.reason` is
   * `turned_off` while it is off. */
  | { shareNewTasks: boolean };

export type SettingsResult = { accepted: boolean; settings: HostSettings };

export function decodeHostSettings(value: unknown, path = "$"): HostSettings {
  const item = object(value, path, [
    "displayLanguage",
    "automaticErrorReports",
    "modelSetupIntroduced",
    "available",
  ]);
  return {
    displayLanguage:
      item.displayLanguage === null
        ? null
        : enumValue(item.displayLanguage, `${path}.displayLanguage`, locales),
    automaticErrorReports: booleanValue(
      item.automaticErrorReports,
      `${path}.automaticErrorReports`,
    ),
    modelSetupIntroduced: booleanValue(
      item.modelSetupIntroduced,
      `${path}.modelSetupIntroduced`,
    ),
    available: booleanValue(item.available, `${path}.available`),
  };
}

export function decodeSettingsResult(value: unknown): SettingsResult {
  const item = object(value, "$", ["accepted", "settings"]);
  return {
    accepted: booleanValue(item.accepted, "$.accepted"),
    settings: decodeHostSettings(item.settings, "$.settings"),
  };
}
