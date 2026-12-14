import { booleanValue, nonNegativeNumber, object } from "./wire-codec.ts";

/**
 * Transition T4 (src/app/identity_migration/legacy_import.zig): the old
 * credentials the identity migration could not move without the user's
 * consent. Only a release build on macOS can have any; elsewhere every field
 * is empty.
 */
export type LegacyCredentials = {
  /** Model keys and connector secrets that wait for the user's consent. */
  items: number;
  /** The one-time notice is still to be shown. */
  notice: boolean;
  /** The import is arranged for the next launch. */
  requested: boolean;
  /** Signing in was left behind and not replaced yet. */
  signIn: boolean;
};

/** Describe; import at the next launch; or answer the notice without importing. */
export type LegacyCredentialsAction = "describe" | "request" | "dismiss";

export function decodeLegacyCredentials(value: unknown): LegacyCredentials {
  const item = object(value, "$", ["items", "notice", "requested", "signIn"]);
  return {
    items: nonNegativeNumber(item.items, "$.items"),
    notice: booleanValue(item.notice, "$.notice"),
    requested: booleanValue(item.requested, "$.requested"),
    signIn: booleanValue(item.signIn, "$.signIn"),
  };
}
