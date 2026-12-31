import { useRef, useState } from "react";
import { officialWebsite, productVersion } from "./product-identity.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { CheckForUpdatesDialog } from "./CheckForUpdatesDialog.tsx";
import { presentUpdate, updatesShown, type Updates } from "./update-model.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";

export function AboutSettingsContent({
  updates,
  onOpenExternalLink,
}: {
  updates: Updates;
  onOpenExternalLink: (url: string) => Promise<boolean>;
}) {
  const { t } = useI18n();
  const checkButton = useRef<HTMLButtonElement>(null);
  const [showCheck, setShowCheck] = useState(false);
  // One browser handoff at a time; a failed one says so until the next.
  const [linkPending, setLinkPending] = useState(false);
  const [linkFailed, setLinkFailed] = useState(false);
  const status = updates.status;
  const view =
    status !== null && updatesShown(status)
      ? presentUpdate(status, desktopPlatform())
      : null;
  const canCheck = view !== null && view.canCheck && updates.pending === null;

  async function visit(url: string) {
    if (linkPending) return;
    setShowCheck(false);
    setLinkPending(true);
    setLinkFailed(false);
    const opened = await onOpenExternalLink(url).catch(() => false);
    setLinkPending(false);
    setLinkFailed(!opened);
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
            {view !== null && (
              <Button
                ref={checkButton}
                size="sm"
                variant="secondary"
                disabled={!canCheck}
                onClick={() => {
                  setLinkFailed(false);
                  setShowCheck(true);
                  updates.act("check");
                }}
              >
                {t("updates.check")}
              </Button>
            )}
            {/* Only where the in-app update cannot get the new version. */}
            {(view === null || view.website) && (
              <Button
                size="sm"
                variant="secondary"
                disabled={linkPending}
                onClick={() => void visit(officialWebsite)}
              >
                {t("updates.website")}
                <Icon name="external-link" />
              </Button>
            )}
          </div>
        </div>
        <div className="settings-about-row">
          <span>{t("about.about_us")}</span>
          <div className="settings-about-actions">
            <Button
              size="sm"
              variant="secondary"
              disabled={linkPending}
              onClick={() => void visit(officialWebsite)}
            >
              {t("about.visit_website")}
              <Icon name="external-link" />
            </Button>
            <Button
              size="sm"
              variant="secondary"
              disabled={linkPending}
              onClick={() =>
                void visit("https://metawork.metask-ai.com/contact.html")
              }
            >
              {t("about.contact_us")}
              <Icon name="external-link" />
            </Button>
          </div>
        </div>
      </div>
      {linkFailed && (
        <p role="alert" className="about-update-error">
          {t("about.browser_failed")}
        </p>
      )}
      <CheckForUpdatesDialog
        open={showCheck}
        onOpenChange={setShowCheck}
        updates={updates}
        returnFocus={checkButton}
        onOpenWebsite={() => void visit(officialWebsite)}
      />
    </>
  );
}
