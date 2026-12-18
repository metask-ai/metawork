import type { ReactNode } from "react";
import {
  AccountAvatarIcon,
  AccountAvatarImage,
} from "../../components/AccountAvatarIcon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import type { AccountView } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { useAccountAvatarImage } from "./hooks.ts";
import "./account-avatar.css";

/**
 * The signed-in account's picture for every account entry. The Host
 * downloads and holds it; the Account view only names it by revision, and
 * the thumbnail tier delivers those bytes. What was delivered belongs to
 * this connection, security epoch, account and revision: when any of them
 * changes it is released, and the neutral picture shows until the Host has
 * delivered the next.
 */
export function AccountAvatar({
  account,
  generation,
  securityEpoch,
  children,
}: {
  account: AccountView;
  /// The connection the picture was delivered on; null while there is none.
  generation: string | null;
  securityEpoch: string;
  children: ReactNode;
}) {
  const image = useAccountAvatarImage(account, generation, securityEpoch);
  return (
    <AccountAvatarImage.Provider value={image}>
      {children}
    </AccountAvatarImage.Provider>
  );
}

/**
 * The account picture in Settings. Signed in, it carries a pencil that opens
 * the Metask account page in the browser: the picture is changed there, and
 * shows here once the window is back in front.
 */
export function SettingsAvatar({
  authenticated,
  disabled,
  onEdit,
}: {
  authenticated: boolean;
  disabled: boolean;
  onEdit: () => void;
}) {
  const { t } = useI18n();
  if (!authenticated)
    return (
      <span
        className="settings-avatar"
        data-avatar-icon="person"
        aria-hidden="true"
      >
        <AccountAvatarIcon />
      </span>
    );
  return (
    <Button
      type="button"
      size="icon"
      variant="ghost"
      className="settings-avatar account-avatar-edit"
      aria-label={t("account.avatar.edit")}
      title={t("account.avatar.edit")}
      disabled={disabled}
      onClick={onEdit}
    >
      <AccountAvatarIcon />
      <span className="account-avatar-pencil" aria-hidden="true">
        <Icon name="edit" />
      </span>
    </Button>
  );
}
