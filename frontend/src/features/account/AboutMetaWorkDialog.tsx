import logoMarkUrl from "../../../../assets/brand/logo-mark.svg?url";
import { productVersion } from "./product-identity.ts";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import { UpdateStatusContent, useUpdateRun } from "./UpdateStatusSection.tsx";
import { presentUpdate, updatesShown, type Updates } from "./update-model.ts";

export function AboutMetaWorkDialog({
  open,
  onOpenChange,
  updates,
  onOpenWebsite,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  updates: Updates;
  /** Opens the official website, where every release can be downloaded. */
  onOpenWebsite: () => void;
}) {
  const { t } = useI18n();
  const { run, confirm, busy } = useUpdateRun(updates);
  const status = updates.status;
  const view =
    status && updatesShown(status)
      ? presentUpdate(status, desktopPlatform())
      : null;
  // The state's one button; "check for updates" where it offers none, since
  // About is not where a check was just made.
  const action = view?.action
    ? {
        action: view.action.action,
        label: t(view.action.label),
        primary: view.action.action !== "cancel",
      }
    : view?.canCheck
      ? { action: "check" as const, label: t("updates.check"), primary: false }
      : null;

  return (
    <Dialog.Root open={open} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup className="about-dialog">
          <Dialog.Close
            className="about-dialog-close"
            aria-label={t("common.close")}
          >
            <Icon name="close" />
          </Dialog.Close>

          <div className="about-dialog-product">
            <span className="about-dialog-mark" aria-hidden="true">
              <img src={logoMarkUrl} alt="" />
            </span>
            <div>
              <Dialog.Title>{t("app.name")}</Dialog.Title>
            </div>
          </div>

          <dl className="about-dialog-build">
            <div>
              <dt>{t("about.developer")}</dt>
              <dd>{t("about.developer_name")}</dd>
            </div>
            <div>
              <dt>{t("about.version")}</dt>
              <dd>
                <code>{productVersion}</code>
              </dd>
            </div>
          </dl>

          <section className="about-updates" aria-label={t("updates.section")}>
            {view && (
              <UpdateStatusContent
                view={view}
                refused={updates.refused}
                // The version row above already names the installed version.
                showInstalled={false}
                title={
                  view.title && (
                    <p className="update-status-line">
                      {t(view.title.id, view.title.values)}
                    </p>
                  )
                }
              />
            )}
            <div className="about-update-actions">
              {action && (
                <Button
                  type="button"
                  size="md"
                  variant={action.primary ? "primary" : "secondary"}
                  disabled={busy}
                  onClick={() => run(action.action)}
                >
                  {action.label}
                </Button>
              )}
              {(view === null || view.website) && (
                <Button
                  type="button"
                  variant="secondary"
                  size="md"
                  onClick={onOpenWebsite}
                >
                  {t("updates.website")}
                  <Icon name="external-link" />
                </Button>
              )}
            </div>
          </section>
          {confirm}
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
