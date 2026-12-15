/**
 * Transition T6, registered as 用户设置的一次性导入 in
 * docs/transition-compatibility.md: the one-time import of the three
 * settings that releases before the Host kept them stored in this WebView's
 * localStorage (display language, automatic error reports, model setup
 * introduction handled).
 * Remove when: 90 days have passed since <V>, the release that switches
 * to the release identity, and at least two public releases have shipped
 * after it.
 * Upgrading from 0.3.x after removal: install the last release before the
 * removal and open it once first.
 * Remove together: this file and its call in host-settings.ts; the Host side
 * (src/app/legacy_preferences_import.zig, whose comment lists the rest);
 * their guard entries and tests; the entry in docs/transition-compatibility.md.
 * Left on users' machines after removal: the three old localStorage keys in
 * a WebView profile that never ran an importing release.
 *
 * Only this file names the old keys.
 */
import type { BridgeClient } from "../services/client.ts";
import {
  readLocalPreference,
  removeLocalPreference,
  type Locale,
} from "../platform/local-preferences.ts";

const legacyKeys = {
  displayLanguage: "metawork.locale",
  automaticErrorReports: "metawork.feedback.automatic-error-reports",
  modelSetupIntroduced: "metawork.model-setup-handled",
} as const;

const locales: readonly string[] = ["en-US", "zh-CN", "pseudo"];

type LegacyValues = Partial<{
  displayLanguage: Locale;
  automaticErrorReports: boolean;
  modelSetupIntroduced: boolean;
}>;

/** What the old keys said, read as the release that wrote them did. */
function readLegacy(): { present: boolean; values: LegacyValues } {
  const language = readLocalPreference(legacyKeys.displayLanguage);
  const automatic = readLocalPreference(legacyKeys.automaticErrorReports);
  const introduced = readLocalPreference(legacyKeys.modelSetupIntroduced);
  const values: LegacyValues = {};
  if (language !== null && locales.includes(language))
    values.displayLanguage = language as Locale;
  // The old release sent reports unless the value was exactly "false".
  if (automatic === "false") values.automaticErrorReports = false;
  else if (automatic === "true") values.automaticErrorReports = true;
  if (introduced === "true") values.modelSetupIntroduced = true;
  return {
    present: language !== null || automatic !== null || introduced !== null,
    values,
  };
}

function forgetLegacy() {
  for (const key of Object.values(legacyKeys)) removeLocalPreference(key);
}

/**
 * Hands the old values to the Host once. They are removed only after the
 * Host recorded them; keys that carry nothing usable are removed at once.
 * A failure leaves them for the next connection.
 */
export async function importLegacyPreferences(
  client: BridgeClient,
): Promise<void> {
  const { present, values } = readLegacy();
  if (!present) return;
  if (Object.keys(values).length === 0) {
    forgetLegacy();
    return;
  }
  const result = await client.importLegacySettings(values);
  if (result.accepted) forgetLegacy();
}
