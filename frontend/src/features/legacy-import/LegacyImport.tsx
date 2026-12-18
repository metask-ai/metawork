/**
 * Transition T4, part of 正式版身份迁移 in docs/transition-compatibility.md:
 * the old model keys and connector secrets the identity migration could not
 * move on macOS without the user's consent. A one-time notice offers to
 * import them, and Settings keeps the offer while any wait. Importing is
 * arranged in the Host and happens at the next launch, when macOS asks once
 * for each item; the Renderer only describes and records the user's answer.
 *
 * Only app/App.tsx uses this feature: the notice in the app shell and the
 * row it hands to Settings.
 *
 * Remove when: 90 days have passed since <V>, the release that switches
 * to the release identity, and at least two public releases have shipped
 * after it.
 * Upgrading from 0.3.x after removal: install the last release before the
 * removal and open it once first.
 * Remove together: this directory, its two uses in app/App.tsx and the
 * Settings slot they fill, the `legacy_import.*` texts, the Bridge command
 * (contracts/commands.ts, contracts/legacy-credentials.ts, services/client.ts)
 * and the Host side listed in src/app/identity_migration/legacy_import.zig.
 * Left on users' machines after removal: nothing of this feature's own.
 */
import { useCallback, useEffect, useState } from "react";

import type { BridgeClient } from "../../services/client.ts";
import type {
  LegacyCredentials,
  LegacyCredentialsAction,
} from "../../contracts/legacy-credentials.ts";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";

export type LegacyImportControl = {
  /** Null until the Host has answered on this connection. */
  state: LegacyCredentials | null;
  busy: boolean;
  /** The last answer could not be recorded. */
  failed: boolean;
  /** Import at the next launch. */
  request: () => void;
  /** Answer the notice without importing; Settings keeps the offer. */
  dismiss: () => void;
};

/** What waits, read on each new connection. */
export function useLegacyImport(
  client: BridgeClient,
  connected: boolean,
  generation: string,
): LegacyImportControl {
  const [state, setState] = useState<LegacyCredentials | null>(null);
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    if (!connected) return;
    let current = true;
    void client
      .legacyCredentials("describe")
      .then((next) => {
        if (current) setState(next);
      })
      .catch(() => {});
    return () => {
      current = false;
    };
  }, [client, connected, generation]);

  const answer = useCallback(
    async (action: LegacyCredentialsAction) => {
      setBusy(true);
      setFailed(false);
      try {
        setState(await client.legacyCredentials(action));
      } catch {
        setFailed(true);
      } finally {
        setBusy(false);
      }
    },
    [client],
  );

  return {
    state,
    busy,
    failed,
    request: () => void answer("request"),
    dismiss: () => void answer("dismiss"),
  };
}

/** The one-time notice, while the Host says it is still to be shown. */
export function LegacyImportNotice({
  control,
  open,
}: {
  control: LegacyImportControl;
  /** Whether the app shell may show a dialog now. */
  open: boolean;
}) {
  const { t } = useI18n();
  const state = control.state;
  return (
    <AlertDialog.Root
      open={open && state !== null && state.notice}
      onOpenChange={(next) => {
        if (!next && !control.busy) control.dismiss();
      }}
    >
      <AlertDialog.Portal>
        <AlertDialog.Backdrop />
        <AlertDialog.Popup>
          <AlertDialog.Title>
            {t("legacy_import.notice_title")}
          </AlertDialog.Title>
          <AlertDialog.Description>
            {t("legacy_import.notice_body", { count: state?.items ?? 0 })}
          </AlertDialog.Description>
          {state?.signIn ? <p>{t("legacy_import.sign_in")}</p> : null}
          {control.failed ? (
            <p role="alert">{t("legacy_import.failed")}</p>
          ) : null}
          <div className="delete-confirmation-actions">
            <Button
              autoFocus
              type="button"
              variant="secondary"
              disabled={control.busy}
              onClick={control.dismiss}
            >
              {t("legacy_import.later")}
            </Button>
            <Button
              type="button"
              variant="primary"
              disabled={control.busy}
              onClick={control.request}
            >
              {t("legacy_import.import")}
            </Button>
          </div>
        </AlertDialog.Popup>
      </AlertDialog.Portal>
    </AlertDialog.Root>
  );
}

/** The Settings entry, while anything waits to be imported. */
export function LegacyImportSettingsRow({
  control,
  disabled,
}: {
  control: LegacyImportControl;
  disabled: boolean;
}) {
  const { t } = useI18n();
  const state = control.state;
  if (state === null || state.items === 0) return null;
  return (
    <div className="settings-row">
      <div>
        <span className="settings-row-label">
          {t("legacy_import.settings_title")}
        </span>
        <p>
          {state.requested
            ? t("legacy_import.requested")
            : t("legacy_import.settings_help", { count: state.items })}
        </p>
        {control.failed ? (
          <p role="alert">{t("legacy_import.failed")}</p>
        ) : null}
      </div>
      <Button
        type="button"
        variant="secondary"
        size="sm"
        disabled={disabled || control.busy || state.requested}
        onClick={control.request}
      >
        {t("legacy_import.import")}
      </Button>
    </div>
  );
}
