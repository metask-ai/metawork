import type { AccountView } from "../../contracts/contracts.ts";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { FeedbackNotice } from "../../components/ui/FeedbackNotice.tsx";
import { accountReasonMessageId } from "../../i18n/account-error.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import { useHostCommandPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { signInFailure } from "../../stores/model-setup.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { AccountSettingsContent } from "./AccountSettingsContent.tsx";
import { accountResultKeys, type AccountCommands } from "./hooks.ts";

/**
 * The Settings page's Account section, as the app composes it: the account
 * the app's snapshot shows, the account's operations (the one instance the
 * app holds, useAccountCommands), and what the account says. Why it is
 * signed out, and a sign-in refresh it could not schedule, show from the
 * account as it is; the result of an operation the person asked for here
 * shows by the controls that asked for it until dismissed. Operations are
 * offered while the session is available and no other one is in flight
 * (the shared keys `account` and `account.cancel`).
 */
export function AccountSettings({
  account,
  metaskStopTargets,
  commands,
}: {
  account: AccountView;
  metaskStopTargets: number;
  commands: AccountCommands;
}) {
  const { t } = useI18n();
  const { unavailable, ready, viewSyncFailed } = useHostSession();
  const busy = useHostCommandPending("account");
  const cancelBusy = useHostCommandPending("account.cancel");
  const statuses = useStore(feedbackStore);
  const results = accountResultKeys.flatMap((key) => {
    const entry = statuses.entries[key];
    return entry && entry.tone === "attention" && !entry.dismissed
      ? [entry]
      : [];
  });
  const notice = accountNotice(account, desktopPlatform());
  const diagnostics = [
    ...(notice?.diagnostic
      ? [{ key: "account", diagnostic: notice.diagnostic }]
      : []),
    ...results.flatMap((entry) =>
      entry.diagnostic
        ? [{ key: entry.key, diagnostic: entry.diagnostic }]
        : [],
    ),
  ];
  return (
    <AccountSettingsContent
      account={account}
      metaskStopTargets={metaskStopTargets}
      accountNotice={
        notice ? (
          <FeedbackNotice
            title={t(notice.title)}
            message={notice.message ? t(notice.message) : undefined}
            detailsLabel={t("feedback.details")}
          />
        ) : null
      }
      accountFeedback={results.map((entry) => (
        <FeedbackNotice
          key={`${statuses.epoch}:${entry.key}:${entry.cycle}`}
          title={t(entry.id, entry.values)}
          detailsLabel={t("feedback.details")}
          dismissLabel={t("feedback.dismiss")}
          onDismiss={() => {
            commands.dismissFeedback(entry.key, entry.cycle);
            window.requestAnimationFrame(() =>
              document
                .querySelector<HTMLElement>("#settings-account h2")
                ?.focus(),
            );
          }}
        />
      ))}
      accountDiagnostics={
        diagnostics.length ? (
          <DiagnosticDisclosure
            label={t("account.diagnostics")}
            key={`${statuses.epoch}:${account.accountId}`}
          >
            {diagnostics.map(({ key, diagnostic }) => (
              <pre className="feedback-notice-details" key={key}>
                {diagnostic}
              </pre>
            ))}
          </DiagnosticDisclosure>
        ) : null
      }
      disabled={unavailable}
      accountDisabled={busy}
      cancelDisabled={viewSyncFailed || !ready || cancelBusy}
      onCancel={commands.cancel}
      onBeginLogin={commands.beginLogin}
      onRetryRefresh={commands.retryRefresh}
      onRefreshAccountSummary={commands.refreshSummary}
      onOpenRecharge={() => commands.openRecharge()}
      onOpenAccountPage={commands.openAccountPage}
      onLogout={commands.logout}
    />
  );
}

/**
 * What the account says of itself, as it is: why it is signed out (the
 * person's own sign-in that did not finish, or one the Host ended), the
 * same as the sign-in notice under the input; or, signed in, that the next
 * sign-in refresh could not be scheduled, beside its retry. `platform`
 * names the credential store the way the person's system does.
 */
export function accountNotice(
  account: AccountView,
  platform: "macos" | "windows" | "linux",
): { title: MessageId; message: MessageId | null; diagnostic: string } | null {
  if (
    account.state === "authenticated" &&
    account.errorCode === "refresh_schedule_failed"
  )
    return {
      title: "account.error.refresh_schedule",
      message: null,
      diagnostic: account.safeDiagnostic,
    };
  const failure = signInFailure(account);
  if (!failure) return null;
  const reason = failure.code
    ? accountReasonMessageId(failure.code, platform)
    : null;
  const diagnostic = failure.own
    ? (account.attempt?.safeDiagnostic ?? "")
    : account.safeDiagnostic;
  if (failure.own)
    return {
      title: "account.sign_in_incomplete",
      message: reason,
      diagnostic,
    };
  return reason ? { title: reason, message: null, diagnostic } : null;
}
