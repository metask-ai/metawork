import { useEffect, useState, type ReactNode } from "react";
import {
  AccountAvatarIcon,
  AccountAvatarImage,
} from "../../components/AccountAvatarIcon.tsx";
import type { PreviewImageResource } from "../../components/PreviewImageView.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import type {
  AccountView,
  MediaThumbnailResult,
} from "../../contracts/contracts.ts";
import type { BridgeClient } from "../../services/client.ts";
import { useHostClient } from "../../services/react/host.tsx";
import { useI18n } from "../../i18n/context.ts";
import "./account-avatar.css";

type AvatarHost = Pick<BridgeClient, "media">;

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
  const client: AvatarHost = useHostClient();
  const revision =
    account.state === "authenticated" ? account.avatarRevision : null;
  const key =
    revision !== null && generation !== null
      ? JSON.stringify([generation, securityEpoch, account.accountId, revision])
      : null;
  const [loaded, setLoaded] = useState<{
    key: string;
    image: PreviewImageResource;
  } | null>(null);
  useEffect(() => {
    if (key === null || revision === null) return;
    const controller = new AbortController();
    let release: (() => void) | undefined;
    const settle = (result: MediaThumbnailResult) => {
      if (result.state !== "ready") return;
      if (controller.signal.aborted) {
        result.release();
        return;
      }
      release = result.release;
      setLoaded({ key, image: result.image });
    };
    // Another revision names another picture; nothing is asked again for
    // this one, and a failure shows the neutral picture.
    void client.media
      .thumbnail(
        { kind: "accountAvatar", revision },
        { signal: controller.signal, priority: "interactive" },
      )
      .then(settle, () => undefined);
    return () => {
      controller.abort();
      release?.();
    };
  }, [client, key, revision]);
  const image = loaded !== null && loaded.key === key ? loaded.image : null;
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
