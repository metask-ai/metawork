import { useRef, useState } from "react";
import { productVersion } from "../../app/product-identity.ts";
import type { UpdateView } from "../../bridge/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Switch } from "../../components/ui/switch.tsx";
import { useI18n } from "../../i18n/context.ts";
import { CheckForUpdatesDialog } from "./CheckForUpdatesDialog.tsx";
import { type UpdateControls, useUpdateActions } from "./update-actions.ts";

type Preference = { enabled: boolean; set: (enabled: boolean) => void };

export function AboutSettingsContent({
  updates,
  updateControls,
  onOpenExternalLink,
  onFeedback,
  automaticErrorReports,
  sessionPrompts,
}: {
  onFeedback?: () => void;
  automaticErrorReports?: Preference;
  sessionPrompts?: Preference;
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
        </div>
        <div className="settings-about-row settings-about-links">
          <span>{t("settings.about_product", { product: t("app.name") })}</span>
          <div className="ms-auto flex max-w-full flex-wrap justify-end gap-2">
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
            {onFeedback && (
              <Button size="sm" variant="secondary" onClick={onFeedback}>
                {t("report.entry")}
              </Button>
            )}
          </div>
        </div>
        {automaticErrorReports && (
          <PreferenceRow
            id="automatic-error-reports"
            title={t("report.automatic_errors")}
            help={t("report.automatic_errors_help")}
            preference={automaticErrorReports}
          />
        )}
        {sessionPrompts && (
          <PreferenceRow
            id="error-session-prompts"
            title={t("report.ask_sessions")}
            help={t("report.ask_sessions_help")}
            preference={sessionPrompts}
          />
        )}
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

function PreferenceRow({
  id,
  title,
  help,
  preference,
}: {
  id: string;
  title: string;
  help: string;
  preference: Preference;
}) {
  return (
    <div className="settings-about-row">
      <div className="min-w-0">
        <div className="font-semibold" id={id}>
          {title}
        </div>
        <p className="text-xs text-(--ui-content-muted)">{help}</p>
      </div>
      <Switch.Root
        className="h-4 w-7 shrink-0 data-checked:bg-(--metask-state-complete)"
        aria-labelledby={id}
        checked={preference.enabled}
        onCheckedChange={preference.set}
      >
        <Switch.Thumb className="size-3 data-checked:translate-x-3" />
      </Switch.Root>
    </div>
  );
}
