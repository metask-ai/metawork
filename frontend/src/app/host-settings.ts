import { useCallback, useEffect, useRef, useState } from "react";

import type { BridgeClient } from "../services/client.ts";
import type { HostSettings, SettingsChange } from "../contracts/settings.ts";
import { useI18n } from "../i18n/context.ts";
import { registerLocalePersistence } from "../i18n/locale-persistence.ts";
import { importLegacyPreferences } from "./legacy-preferences-import.ts";

const allowPseudoLocale = import.meta.env.DEV;

export type HostSettingsControl = {
  /** Null until the Host has answered on this connection. */
  settings: HostSettings | null;
  /** Records one change; false when the Host could not record it. */
  update: (change: SettingsChange) => Promise<boolean>;
};

/**
 * The settings the user decides, which the Host keeps. They are read on every
 * new connection, after the one-time import of values an older release kept
 * in this WebView. The language the Host holds replaces the one shown, and a
 * language the user picks is recorded in the Host.
 */
export function useHostSettings(
  client: BridgeClient,
  connected: boolean,
  generation: string,
): HostSettingsControl {
  const { locale, setLocale } = useI18n();
  const [settings, setSettings] = useState<HostSettings | null>(null);
  const known = useRef<HostSettings | null>(null);
  const shown = useRef(locale);
  useEffect(() => {
    shown.current = locale;
  }, [locale]);

  const adopt = useCallback((next: HostSettings) => {
    known.current = next;
    setSettings(next);
  }, []);

  useEffect(() => {
    if (!connected) return;
    let current = true;
    void (async () => {
      // A failed import keeps the old values for the next connection.
      await importLegacyPreferences(client).catch(() => {});
      const described = await client.describeSettings();
      if (!current) return;
      adopt(described);
      const language = described.displayLanguage;
      if (
        language !== null &&
        language !== shown.current &&
        (language !== "pseudo" || allowPseudoLocale)
      )
        setLocale(language);
    })().catch(() => {});
    return () => {
      current = false;
    };
  }, [adopt, client, connected, generation, setLocale]);

  const update = useCallback(
    async (change: SettingsChange) => {
      const result = await client.updateSettings(change);
      adopt(result.settings);
      return result.accepted;
    },
    [adopt, client],
  );

  useEffect(
    () =>
      registerLocalePersistence((next) => {
        const current = known.current;
        // Unknown before the Host answers; the Host's own value needs no write.
        if (!current || current.displayLanguage === next) return;
        void update({ displayLanguage: next }).catch(() => {});
      }),
    [update],
  );

  return { settings, update };
}
