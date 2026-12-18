import type { AccountView } from "../../contracts/contracts.ts";
import type { MessageId } from "../../i18n/context.ts";
import { accountErrorMessageId } from "../../i18n/account-error.ts";

/**
 * Why the system credential store did not do what Account asked, in the
 * name the platform gives its store: the macOS keychain, the Windows
 * Credential Manager. Null for any other error.
 */
function credentialStoreMessageId(
  code: AccountView["errorCode"],
  platform: "macos" | "windows" | "linux",
): MessageId | null {
  switch (code) {
    case "credential_store_read_locked":
    case "credential_store_write_locked":
    case "credential_store_delete_locked":
      return platform === "macos"
        ? "account.feedback.credential_locked_macos"
        : "account.feedback.credential_locked";
    case "credential_store_read_denied":
    case "credential_store_write_denied":
    case "credential_store_delete_denied":
      return platform === "macos"
        ? "account.feedback.credential_denied_macos"
        : platform === "windows"
          ? "account.feedback.credential_denied_windows"
          : "account.feedback.credential_denied";
    case "credential_store_read_failed":
      return "account.feedback.credential_read";
    case "credential_store_write_failed":
      return "account.feedback.credential_write";
    case "credential_store_delete_failed":
      return "account.feedback.credential_delete";
    default:
      return null;
  }
}

/**
 * A recent observation, neither current service health nor an attempt result.
 * `platform` names the credential store the way the person's system does.
 */
export function accountFeedback(
  account: AccountView,
  platform: "macos" | "windows" | "linux",
): { id: MessageId; diagnostic?: string } | null {
  const code = account.errorCode;
  if (code === "none" || code === "user_cancelled") return null;
  const specific: Partial<Record<AccountView["errorCode"], MessageId>> = {
    metask_rate_limited: "account.feedback.rate_limited",
    metask_service_unavailable: "account.feedback.service_unavailable",
  };
  return {
    id:
      credentialStoreMessageId(code, platform) ??
      specific[code] ??
      accountErrorMessageId(code),
    diagnostic: account.safeDiagnostic || undefined,
  };
}
