import type { AccountErrorCode } from "../contracts/contracts.ts";
import type { MessageId, useI18n } from "./context.ts";

export function accountErrorMessageId(code: AccountErrorCode): MessageId {
  switch (code) {
    case "deadline_exceeded":
      return "account.error.deadline";
    case "oauth_bind_failed":
      return "account.error.bind";
    case "oauth_browser_open_failed":
      return "account.error.browser";
    case "oauth_callback_rejected":
    case "oauth_exchange_failed":
      return "account.error.authorization";
    case "token_refresh_failed":
      return "account.error.refresh";
    case "metask_unauthorized":
      return "account.error.metask_access";
    case "metask_rate_limited":
    case "metask_service_unavailable":
      return "account.error.service";
    case "credential_store_read_failed":
    case "credential_store_write_failed":
    case "credential_store_delete_failed":
    case "credential_store_read_locked":
    case "credential_store_write_locked":
    case "credential_store_delete_locked":
    case "credential_store_read_denied":
    case "credential_store_write_denied":
    case "credential_store_delete_denied":
      return "account.error.credentials";
    case "refresh_schedule_failed":
      return "account.error.refresh_schedule";
    default:
      return "account.error.generic";
  }
}

export function accountErrorText(
  code: AccountErrorCode,
  t: ReturnType<typeof useI18n>["t"],
) {
  return t(accountErrorMessageId(code));
}

/**
 * Why the system credential store did not do what Account asked, in the
 * name the platform gives its store: the macOS keychain, the Windows
 * Credential Manager. Null for any other error.
 */
function credentialStoreMessageId(
  code: AccountErrorCode,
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
 * The reason an account operation of the person's did not go through, or
 * the Host ended a sign-in, as the sign-in notice and Account settings say
 * it. `platform` names the credential store the way the person's system
 * does. Null when there is nothing to say: no error, a cancellation, or a
 * code only a refused command carries, which the refreshed account already
 * answers.
 */
export function accountReasonMessageId(
  code: AccountErrorCode,
  platform: "macos" | "windows" | "linux",
): MessageId | null {
  switch (code) {
    case "none":
    case "user_cancelled":
    case "operation_in_progress":
    case "metask_platform_unsupported":
    case "generation_mismatch":
      return null;
    case "metask_rate_limited":
      return "account.feedback.rate_limited";
    case "metask_service_unavailable":
      return "account.feedback.service_unavailable";
    default:
      return (
        credentialStoreMessageId(code, platform) ?? accountErrorMessageId(code)
      );
  }
}
