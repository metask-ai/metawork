import { useEffect, useRef, useState } from "react";

import { productVersion } from "../../app/product-identity.ts";
import type { AccountView, UpdateView } from "../../bridge/contracts.ts";
import { AccountAvatarIcon } from "../../components/AccountAvatarIcon.tsx";
import { SignOutConfirmation } from "../../components/SignOutConfirmation.tsx";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Menu } from "../../components/ui/menu.tsx";
import { Tooltip } from "../../components/ui/tooltip.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  accountIdentityLabel,
  accountUnconfirmed,
} from "../../workbench/account-identity.ts";
import { AboutMetaWorkDialog } from "./AboutMetaWorkDialog.tsx";
import { CheckForUpdatesDialog } from "./CheckForUpdatesDialog.tsx";
import { type UpdateControls, useUpdateActions } from "./update-actions.ts";

export function AccountIdentity({
  account,
  metaskStopTargets,
  active,
  disabled,
  cancelDisabled,
  onOpenSettings,
  onOpenMembership,
  onOpenInvitation,
  invitationRewardU,
  membership,
  onBeginLogin,
  onRetryRefresh,
  onCancel,
  onLogout,
  updates,
  updateControls,
  onFeedback,
}: {
  onFeedback?: () => void;
  account: AccountView;
  metaskStopTargets: number;
  active: boolean;
  disabled: boolean;
  cancelDisabled: boolean;
  onOpenSettings: () => void;
  onOpenMembership?: () => void;
  onOpenInvitation?: () => void;
  invitationRewardU?: number;
  membership?: {
    vipLevel: number | null;
    balanceU: number | null;
    example?: boolean;
  };
  onBeginLogin: () => void;
  onRetryRefresh: () => void;
  onCancel: () => void;
  onLogout: () => void;
  updates: UpdateView;
  updateControls: UpdateControls;
}) {
  const { t, locale } = useI18n();
  const trigger = useRef<HTMLButtonElement>(null);
  const [open, setOpen] = useState(false);
  const [aboutOpen, setAboutOpen] = useState(false);
  const [confirmSignOut, setConfirmSignOut] = useState(false);
  const aboutReturnFocus = useRef<HTMLButtonElement | null>(null);
  const manualUpdate = useUpdateActions(updates, updateControls);
  const authenticated = account.state === "authenticated";
  const identityName = authenticated
    ? accountIdentityLabel(account, t("account.signed_in"))
    : t("account.provider");
  const unconfirmed = accountUnconfirmed(account);
  const identityStatus =
    account.state === "checking"
      ? t(unconfirmed ? "account.unconfirmed.title" : "account.checking.title")
      : account.state === "authorizing"
        ? t("account.authorizing.title")
        : account.state === "signed_out"
          ? t("account.signed_out")
          : null;
  const pending =
    account.state === "checking" || account.state === "authorizing";
  const { actions } = account;
  const recovery =
    actions.retry || actions.login || actions.clear || actions.cancel;

  useEffect(() => {
    if (!actions.logout) setConfirmSignOut(false);
  }, [actions.logout]);

  function choose(action: () => void) {
    setOpen(false);
    action();
  }

  return (
    <>
      <Menu.Root open={open} onOpenChange={setOpen}>
        <div className="account-identity">
          <Menu.Portal>
            <Menu.Positioner side="right" align="end" sideOffset={8}>
              <Menu.Popup
                className={`account-menu${authenticated && onOpenMembership ? " account-menu-rich" : ""}`}
                aria-label={t("app.account_and_application_menu")}
              >
                {(authenticated || pending) && (
                  <>
                    {authenticated && onOpenMembership ? (
                      <>
                        <div className="account-menu-profile">
                          <span
                            className="account-menu-profile-avatar"
                            aria-hidden="true"
                          >
                            <AccountAvatarIcon />
                          </span>
                          <strong title={identityName}>{identityName}</strong>
                          {membership?.example && (
                            <small className="account-menu-membership-example">
                              {t("membership.example")}
                            </small>
                          )}
                        </div>
                        <div className="account-menu-membership-card">
                          <Menu.Item
                            className="account-menu-membership-column"
                            onClick={() => choose(onOpenMembership)}
                          >
                            <span className="account-menu-membership-label">
                              {t("account.membership.current_tier")}
                            </span>
                            <strong>
                              {typeof membership?.vipLevel === "number"
                                ? `VIP${membership.vipLevel}`
                                : t("account.membership.tier_unsynced")}
                            </strong>
                            <span
                              className="account-menu-membership-action"
                              data-primary="true"
                            >
                              {t("account.membership.view_tier")}
                            </span>
                          </Menu.Item>
                          <Menu.Item
                            className="account-menu-membership-column"
                            onClick={() => choose(onOpenMembership)}
                          >
                            <span className="account-menu-membership-label">
                              {t("account.membership.u_balance")}
                            </span>
                            <strong>
                              {typeof membership?.balanceU === "number"
                                ? membership.balanceU.toLocaleString(locale, {
                                    maximumFractionDigits: 2,
                                  })
                                : "—"}
                              <small> U</small>
                            </strong>
                            <span className="account-menu-membership-action">
                              {t("account.membership.top_up")}
                            </span>
                          </Menu.Item>
                        </div>
                      </>
                    ) : (
                      <div className="account-menu-heading">
                        <strong title={identityName}>
                          {identityStatus ?? identityName}
                        </strong>
                      </div>
                    )}
                    <Menu.Separator />
                  </>
                )}
                {actions.retry && (
                  <Menu.Item
                    disabled={disabled}
                    onClick={() => choose(onRetryRefresh)}
                  >
                    <Icon name="refresh" />
                    {t("account.retry_now")}
                  </Menu.Item>
                )}
                {actions.login && (
                  <Menu.Item
                    disabled={disabled}
                    onClick={() => choose(onBeginLogin)}
                  >
                    <Icon name="account" />
                    {t(
                      account.state === "signed_out"
                        ? "account.login"
                        : "account.login_again",
                    )}
                  </Menu.Item>
                )}
                {actions.clear && (
                  <Menu.Item
                    disabled={disabled}
                    onClick={() => choose(onLogout)}
                  >
                    <Icon name="logout" />
                    {t("account.clear_residue")}
                  </Menu.Item>
                )}
                {actions.cancel && (
                  <Menu.Item
                    disabled={cancelDisabled}
                    onClick={() => choose(onCancel)}
                  >
                    <Icon name="close" />
                    {t("account.cancel")}
                  </Menu.Item>
                )}
                {recovery && <Menu.Separator />}
                {onOpenInvitation && (
                  <Menu.Item onClick={() => choose(onOpenInvitation)}>
                    <Icon name="gift" />
                    {t("account.invite")}
                    {invitationRewardU !== undefined && (
                      <span className="ml-auto text-(--metask-primary)">
                        {t("account.invite_reward", {
                          reward: invitationRewardU,
                        })}
                      </span>
                    )}
                  </Menu.Item>
                )}
                <Menu.Item onClick={() => choose(onOpenSettings)}>
                  <Icon name="settings" />
                  {t("settings.title")}
                </Menu.Item>
                <Menu.Item
                  disabled={manualUpdate.checkDisabled}
                  onClick={() => choose(() => void manualUpdate.act("check"))}
                >
                  <Icon name="update-available" />
                  {t("updates.check")}
                  <span className="ml-auto text-(--ui-content-muted)">
                    v{productVersion}
                  </span>
                </Menu.Item>
                {onFeedback && (
                  <Menu.Item onClick={() => choose(onFeedback)}>
                    <Icon name="messages" />
                    {t("report.entry")}
                  </Menu.Item>
                )}
                {actions.logout && (
                  <>
                    <Menu.Separator />
                    <Menu.Item
                      disabled={disabled}
                      onClick={() => choose(() => setConfirmSignOut(true))}
                    >
                      <Icon name="logout" />
                      {t("account.logout_short")}
                    </Menu.Item>
                  </>
                )}
              </Menu.Popup>
            </Menu.Positioner>
          </Menu.Portal>
          {updates.updateAvailable && (
            <Tooltip.Root>
              <Tooltip.Trigger
                type="button"
                className="account-update-trigger focus-ring"
                aria-label={t("updates.open", {
                  version: updates.latestVersion!,
                })}
                aria-haspopup="dialog"
                disabled={updateControls.disabled}
                onClick={(event) => {
                  aboutReturnFocus.current = event.currentTarget;
                  choose(() => setAboutOpen(true));
                }}
              >
                <Icon name="download" />
                <span>
                  {t(
                    updates.installState === "ready"
                      ? "updates.restart_to_install"
                      : "updates.badge",
                  )}
                </span>
              </Tooltip.Trigger>
              <Tooltip.Portal>
                <Tooltip.Positioner side="right">
                  <Tooltip.Popup>{t("updates.available")}</Tooltip.Popup>
                </Tooltip.Positioner>
              </Tooltip.Portal>
            </Tooltip.Root>
          )}
          <Menu.Trigger
            ref={trigger}
            className="account-identity-trigger focus-ring"
            data-active={active}
            aria-label={
              account.state === "signed_out"
                ? `${t("account.login_short")} · ${t("app.account_and_application_menu")}`
                : t("app.account_and_application_menu")
            }
            aria-description={identityStatus ?? identityName}
            title={identityStatus ?? identityName}
          >
            {authenticated ? (
              <span
                className="account-avatar"
                data-avatar-icon="person"
                aria-hidden="true"
              >
                <AccountAvatarIcon />
              </span>
            ) : pending ? (
              <Icon name="account" />
            ) : (
              t("account.login_short")
            )}
          </Menu.Trigger>
        </div>
      </Menu.Root>

      <CheckForUpdatesDialog
        updates={updates}
        actions={manualUpdate}
        returnFocus={trigger}
      />
      <AboutMetaWorkDialog
        updates={updates}
        updateControls={updateControls}
        open={aboutOpen}
        onOpenChange={(nextOpen) => {
          setAboutOpen(nextOpen);
          if (!nextOpen) {
            window.requestAnimationFrame(() => {
              const target = aboutReturnFocus.current;
              (target?.isConnected && !target.disabled
                ? target
                : trigger.current
              )?.focus();
            });
          }
        }}
      />

      <AlertDialog.Root
        open={actions.logout && confirmSignOut}
        onOpenChange={setConfirmSignOut}
      >
        <SignOutConfirmation
          disabled={disabled}
          stopTargets={metaskStopTargets}
          onLogout={onLogout}
        />
      </AlertDialog.Root>
    </>
  );
}
