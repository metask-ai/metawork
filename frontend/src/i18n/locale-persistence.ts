import type { Locale } from "./runtime.ts";

type Persist = (locale: Locale) => void;

let persist: Persist | null = null;

/**
 * The display language is a setting the Host keeps. The i18n provider only
 * changes the language shown; whoever holds the Host connection registers
 * here to record the user's choice. Returns the unregistration.
 */
export function registerLocalePersistence(fn: Persist): () => void {
  persist = fn;
  return () => {
    if (persist === fn) persist = null;
  };
}

/** Called by the provider for every language it switches to. */
export function localeChosen(locale: Locale): void {
  persist?.(locale);
}
