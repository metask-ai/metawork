import { useRef, useState } from "react";
import { productVersion } from "../../app/product-identity.ts";
import type { UpdateView } from "../../bridge/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { CheckForUpdatesDialog } from "./CheckForUpdatesDialog.tsx";
import { type UpdateControls, useUpdateActions } from "./update-actions.ts";

export function AboutSettingsContent({
  updates,
  updateControls,
  onOpenExternalLink,
}: {
  updates: UpdateView;
  updateControls: UpdateControls;
  onOpenExternalLink: (url: string) => Promise<boolean>;
}) {
  const { t } = useI18n();
  const checkButton = useRef<HTMLButtonElement>(null);
  const [showCheck, setShowCheck] = useState(false);
  const actions = useUpdateActions(updates, updateControls);
  const linksDisabled = updateControls.disabled || actions.pending !== null;

  function visit(open: () => Promise<boolean>) {
    setShowCheck(false);
    void actions.act("website", open);
  }

  return (
    <>
      <div className="settings-preference-list">
        <div className="settings-about-row">
          <div className="flex min-w-0 flex-wrap items-baseline gap-x-1.5">
            <span className="font-semibold">{t("about.current_version")}</span>
            <span className="text-xs text-(--ui-content-muted)">
              v{productVersion}
            </span>
          </div>
          <div className="settings-about-actions">
            <Button
              ref={checkButton}
              size="sm"
              variant="secondary"
              disabled={actions.checkDisabled}
              onClick={() => {
                setShowCheck(true);
                void actions.act("check");
              }}
            >
              {t("updates.check")}
            </Button>
            <Button
              size="sm"
              variant="secondary"
              disabled={actions.browserDisabled}
              onClick={() => {
                setShowCheck(false);
                void actions.downloadInBrowser();
              }}
            >
              {t("updates.download")}
            </Button>
          </div>
        </div>
        <div className="settings-about-row">
          <span>{t("about.about_us")}</span>
          <div className="settings-about-actions">
            <Button
              size="sm"
              variant="secondary"
              disabled={linksDisabled}
              onClick={() => visit(updateControls.website)}
            >
              {t("about.visit_website")}
              <Icon name="external-link" />
            </Button>
            <Button
              size="sm"
              variant="secondary"
              disabled={linksDisabled}
              onClick={() =>
                visit(() =>
                  onOpenExternalLink(
                    "https://metawork.metask-ai.com/contact.html",
                  ),
                )
              }
            >
              {t("about.contact_us")}
              <Icon name="external-link" />
            </Button>
          </div>
        </div>
      </div>
      {!showCheck && actions.commandError && (
        <p role="alert" className="about-update-error">
          {actions.commandError}
        </p>
      )}
      {showCheck && (
        <CheckForUpdatesDialog
          updates={updates}
          actions={actions}
          returnFocus={checkButton}
        />
      )}
    </>
  );
}
