export type Locale = "en-US" | "zh-CN" | "pseudo";

export function readLocalPreference(key: string): string | null {
  if (typeof window === "undefined") return null;
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
}

export function writeLocalPreference(key: string, value: string): void {
  if (typeof window === "undefined") return;
  try {
    window.localStorage.setItem(key, value);
  } catch {
    // Preferences are optional. A storage policy must not make the app unusable.
  }
}

export function removeLocalPreference(key: string): void {
  if (typeof window === "undefined") return;
  try {
    window.localStorage.removeItem(key);
  } catch {
    // As for writes: storage policy must not make the app unusable.
  }
}
