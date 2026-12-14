import type { RefObject } from "react";
import { RechargeMembership } from "./RechargeMembership.tsx";
import type { AccountView } from "../../contracts/contracts.ts";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { FeedbackNotice } from "../../components/ui/FeedbackNotice.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useHostCommandPending } from "../../services/react/host-command.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { AccountSettingsContent } from "./AccountSettingsContent.tsx";
import type { AccountCommands } from "./hooks.ts";

/**
 * The Settings page's Account section, as the app composes it: the account
 * the app's snapshot shows, the account's operations (the one instance the
 * app holds, useAccountCommands), and what the account says of them. Its
 * feedback entries show here until dismissed, with their diagnostics.
 * Operations are offered while the session is available and no other one
 * is in flight (the shared keys `account` and `account.cancel`).
 */
export function AccountSettings({
  account,
  metaskStopTargets,
  commands,
  billing,
}: {
  account: AccountView;
  metaskStopTargets: number;
  commands: AccountCommands;
  billing?: {
    headingRef: RefObject<HTMLHeadingElement | null>;
    onCheckout: () => void;
  };
}) {
  const { t } = useI18n();
  const { unavailable, ready, viewSyncFailed } = useHostSession();
  const busy = useHostCommandPending("account");
  const cancelBusy = useHostCommandPending("account.cancel");
  const statuses = useStore(feedbackStore);
  const feedbackEntries = Object.values(statuses.entries).flatMap((entry) =>
    entry && entry.audience.scope === "account" && !entry.dismissed
      ? [entry]
      : [],
  );
  const accountFeedback = feedbackEntries.map((entry) => (
    <FeedbackNotice
      key={`${statuses.epoch}:${entry.key}:${entry.cycle}`}
      title={t(entry.id, entry.values)}
      detailsLabel={t("feedback.details")}
      dismissLabel={t("feedback.dismiss")}
      pending={entry.tone === "quiet"}
      onDismiss={() => {
        commands.dismissFeedback(entry.key, entry.cycle);
        window.requestAnimationFrame(() =>
          document
            .querySelector<HTMLElement>(
              billing ? "#membership-title" : "#settings-account h2",
            )
            ?.focus(),
        );
      }}
    />
  ));
  if (billing) {
    return (
      <RechargeMembership
        authenticated={account.state === "authenticated"}
        disabled={unavailable || busy}
        loginAvailable={account.actions.login}
        onLogin={commands.beginLogin}
        onCheckout={billing.onCheckout}
        headingRef={billing.headingRef}
        feedback={accountFeedback}
      />
    );
  }
  return (
    <AccountSettingsContent
      account={account}
      metaskStopTargets={metaskStopTargets}
      accountFeedback={accountFeedback}
      accountDiagnostics={
        Object.values(statuses.entries).some(
          (entry) => entry?.audience.scope === "account" && entry.diagnostic,
        ) ? (
          <DiagnosticDisclosure
            label={t("account.diagnostics")}
            key={`${statuses.epoch}:${account.accountId}`}
          >
            {Object.values(statuses.entries).map((entry) =>
              entry?.audience.scope === "account" && entry.diagnostic ? (
                <pre className="feedback-notice-details" key={entry.key}>
                  {entry.diagnostic}
                </pre>
              ) : null,
            )}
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
      onOpenRecharge={commands.openRecharge}
      onLogout={commands.logout}
    />
  );
}
