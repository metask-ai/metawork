import type { ReactNode } from "react";
import type { AccountView } from "../../contracts/contracts.ts";
import { SettingsAvatar } from "./AccountAvatar.tsx";
import { AccountName } from "./AccountName.tsx";
import { SignOutConfirmation } from "../../components/SignOutConfirmation.tsx";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  accountIdentityLabel,
  accountUnconfirmed,
} from "../../stores/account-identity.ts";
import {
  AccountRecharge,
  AccountUsageSummary,
} from "./AccountUsageSummary.tsx";

/**
 * The Settings page's Account section, under its heading: who is signed
 * in, what the account offers, what it says of itself, the results of the
 * operations asked for here, the usage and signing out.
 */
export function AccountSettingsContent({
  account,
  metaskStopTargets,
  accountNotice,
  accountFeedback,
  accountDiagnostics,
  disabled,
  accountDisabled,
  cancelDisabled,
  onCancel,
  onBeginLogin,
  onRetryRefresh,
  onRefreshAccountSummary,
  onOpenRecharge,
  onOpenAccountPage,
  onLogout,
}: {
  account: AccountView;
  metaskStopTargets: number;
  /** What the account says of itself as it is: why it is signed out. */
  accountNotice?: ReactNode;
  /** The results of the operations asked for here, by their controls. */
  accountFeedback?: ReactNode;
  accountDiagnostics?: ReactNode;
  disabled: boolean;
  accountDisabled: boolean;
  cancelDisabled: boolean;
  onCancel: () => void;
  onBeginLogin: () => void;
  onRetryRefresh: () => void;
  onRefreshAccountSummary: () => void;
  onOpenRecharge: () => void;
  onOpenAccountPage: () => void;
  onLogout: () => void;
}) {
  const { t } = useI18n();
  const authenticated = account.state === "authenticated";
  const unconfirmed = accountUnconfirmed(account);
  const accountIdentityTitle = authenticated
    ? accountIdentityLabel(account, t("account.signed_in"))
    : account.state === "checking"
      ? t(unconfirmed ? "account.unconfirmed.title" : "account.checking.title")
      : account.state === "authorizing"
        ? t("account.authorizing.title")
        : t("account.sign_in_required.title");
  const accountIdentityBody =
    account.state === "checking"
      ? t(unconfirmed ? "account.unconfirmed.body" : "account.checking.body")
      : account.state === "authorizing"
        ? t("account.authorizing.body")
        : t("account.sign_in_required.body");
  return (
    <>
      <div className="settings-group">
        <h3 className="settings-group-label">
          {t("settings.account_profile")}
        </h3>
        <div
          className="settings-identity-row"
          data-session-state={account.state}
        >
          <SettingsAvatar
            authenticated={authenticated}
            disabled={disabled || accountDisabled}
            onEdit={onOpenAccountPage}
          />
          <div className="settings-identity-copy">
            {authenticated ? (
              <AccountName
                name={accountIdentityTitle}
                vipLevel={account.summary.vipLevel}
              />
            ) : (
              <strong title={accountIdentityTitle}>
                {accountIdentityTitle}
              </strong>
            )}
            {authenticated ? (
              <div className="settings-identity-meta">
                {account.emailHint &&
                account.emailHint !== accountIdentityTitle ? (
                  <span title={account.emailHint}>{account.emailHint}</span>
                ) : null}
                {account.phoneHint &&
                account.phoneHint !== accountIdentityTitle ? (
                  <span title={account.phoneHint}>{account.phoneHint}</span>
                ) : null}
              </div>
            ) : (
              <span>{accountIdentityBody}</span>
            )}
          </div>
          {authenticated && account.summary.usageEligibility !== "disabled" ? (
            <AccountRecharge
              disabled={disabled || accountDisabled}
              onRecharge={onOpenRecharge}
            />
          ) : null}
          {account.actions.cancel ? (
            <Button
              className="settings-identity-action"
              variant="secondary"
              size="sm"
              disabled={cancelDisabled}
              onClick={onCancel}
            >
              {t("common.cancel")}
            </Button>
          ) : account.actions.retry ||
            account.actions.login ||
            account.actions.clear ? (
            <div className="settings-identity-action settings-identity-actions">
              {account.actions.retry ? (
                <Button
                  variant="secondary"
                  size="sm"
                  disabled={disabled || accountDisabled}
                  onClick={onRetryRefresh}
                >
                  {t(
                    authenticated
                      ? "account.retry_refresh"
                      : "account.retry_now",
                  )}
                </Button>
              ) : null}
              {account.actions.login ? (
                <Button
                  variant="secondary"
                  size="sm"
                  disabled={disabled || accountDisabled}
                  onClick={onBeginLogin}
                >
                  {t(
                    account.state === "signed_out"
                      ? "account.login"
                      : "account.login_again",
                  )}
                </Button>
              ) : null}
              {account.actions.clear ? (
                <Button
                  variant="secondary"
                  size="sm"
                  disabled={disabled || accountDisabled}
                  onClick={onLogout}
                >
                  {t("account.clear_residue")}
                </Button>
              ) : null}
            </div>
          ) : null}
        </div>
      </div>

      {accountNotice}
      {accountFeedback}
      {accountDiagnostics}

      {authenticated && (
        <AccountUsageSummary
          summary={account.summary}
          disabled={disabled || accountDisabled}
          onRefresh={onRefreshAccountSummary}
        />
      )}

      {account.actions.logout && (
        <div className="settings-group">
          <AlertDialog.Root>
            <AlertDialog.Trigger
              render={<Button variant="danger" size="lg" className="w-full" />}
              disabled={disabled || accountDisabled}
            >
              {t("account.logout")}
            </AlertDialog.Trigger>
            <SignOutConfirmation
              disabled={disabled || accountDisabled}
              stopTargets={metaskStopTargets}
              onLogout={onLogout}
            />
          </AlertDialog.Root>
        </div>
      )}
    </>
  );
}
