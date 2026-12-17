import { useEffect, useRef, useState } from "react";

import { productVersion } from "./product-identity.ts";
import type { AccountView } from "../../contracts/contracts.ts";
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
} from "../../stores/account-identity.ts";
import { AboutMetaWorkDialog } from "./AboutMetaWorkDialog.tsx";
import { CheckForUpdatesDialog } from "./CheckForUpdatesDialog.tsx";
import {
  presentUpdate,
  updateMarker,
  updatesShown,
  type Updates,
} from "./update-model.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";

export function AccountIdentity({
  account,
  metaskStopTargets,
  active,
  disabled,
  cancelDisabled,
  onOpenSettings,
  onBeginLogin,
  onRetryRefresh,
  onCancel,
  onLogout,
  updates,
  onOpenWebsite,
  onFeedback,
}: {
  onFeedback?: () => void;
  account: AccountView;
  metaskStopTargets: number;
  active: boolean;
  disabled: boolean;
  cancelDisabled: boolean;
  onOpenSettings: () => void;
  onBeginLogin: () => void;
  onRetryRefresh: () => void;
  onCancel: () => void;
  onLogout: () => void;
  updates: Updates;
  /** Opens the official website, where every release can be downloaded. */
  onOpenWebsite: () => void;
}) {
  const { t } = useI18n();
  const trigger = useRef<HTMLButtonElement>(null);
  const [open, setOpen] = useState(false);
  const [aboutOpen, setAboutOpen] = useState(false);
  const [confirmSignOut, setConfirmSignOut] = useState(false);
  const aboutReturnFocus = useRef<HTMLButtonElement | null>(null);
  const [checkOpen, setCheckOpen] = useState(false);
  // The launch that switched to a new release says so once, until the
  // person opens About.
  const [updatedSeen, setUpdatedSeen] = useState(false);
  const status = updates.status;
  const marker = updateMarker(status);
  const updatedTo =
    marker === null && !updatedSeen ? (status?.lastUpdated?.to ?? null) : null;
  const checkShown = updatesShown(status);
  // Opening the dialog on a download or a ready release shows it rather
  // than starting a check the SDK would refuse.
  const canCheck =
    status !== null &&
    checkShown &&
    presentUpdate(status, desktopPlatform()).canCheck;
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
                className="account-menu"
                aria-label={t("app.account_and_application_menu")}
              >
                {(authenticated || pending) && (
                  <>
                    <div className="account-menu-heading">
                      {authenticated && (
                        <span className="account-avatar" aria-hidden="true">
                          <AccountAvatarIcon />
                        </span>
                      )}
                      <strong title={identityName}>
                        {identityStatus ?? identityName}
                      </strong>
                    </div>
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
                <Menu.Item onClick={() => choose(onOpenSettings)}>
                  <Icon name="settings" />
                  {t("settings.title")}
                </Menu.Item>
                <Menu.Item
                  disabled={!checkShown || updates.pending !== null}
                  onClick={() =>
                    choose(() => {
                      setCheckOpen(true);
                      if (canCheck) updates.act("check");
                    })
                  }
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
          {(marker !== null || updatedTo !== null) && (
            <Tooltip.Root>
              <Tooltip.Trigger
                type="button"
                className="account-update-trigger focus-ring"
                aria-label={t("updates.open")}
                aria-haspopup="dialog"
                onClick={(event) => {
                  aboutReturnFocus.current = event.currentTarget;
                  choose(() => {
                    setUpdatedSeen(true);
                    setAboutOpen(true);
                  });
                }}
              >
                <Icon name="download" />
                <span>
                  {marker === "ready"
                    ? t("updates.restart_to_install")
                    : marker === "available"
                      ? t("updates.badge")
                      : t("updates.updated_to", { version: updatedTo! })}
                </span>
              </Tooltip.Trigger>
              <Tooltip.Portal>
                <Tooltip.Positioner side="right">
                  <Tooltip.Popup>{t("updates.open")}</Tooltip.Popup>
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
        open={checkOpen}
        onOpenChange={setCheckOpen}
        updates={updates}
        returnFocus={trigger}
        onOpenWebsite={onOpenWebsite}
      />
      <AboutMetaWorkDialog
        updates={updates}
        onOpenWebsite={onOpenWebsite}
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
