import logoMarkUrl from "../../../../assets/brand/logo-ui-glass.png?url";
import { productVersion } from "./product-identity.ts";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { UpdateStatusSection } from "./UpdateStatusSection.tsx";
import { updatesShown, type Updates } from "./update-model.ts";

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
  const status = updates.status;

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
            {status && updatesShown(status) && (
              <UpdateStatusSection updates={updates} status={status} />
            )}
            <div className="about-update-actions">
              <Button
                type="button"
                variant="secondary"
                size="md"
                onClick={onOpenWebsite}
              >
                {t("updates.website")}
                <Icon name="external-link" />
              </Button>
            </div>
          </section>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
