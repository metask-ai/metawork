import type { RefObject } from "react";

import logoMarkUrl from "../../../../assets/brand/logo-mark.svg?url";
import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import { UpdateStatusContent, useUpdateRun } from "./UpdateStatusSection.tsx";
import { presentUpdate, type Updates } from "./update-model.ts";

/**
 * What a "check for updates" the person asked for found, as it goes: the
 * state is the title, and the buttons are what that state offers.
 */
export function CheckForUpdatesDialog({
  open,
  onOpenChange,
  updates,
  returnFocus,
  onOpenWebsite,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  updates: Updates;
  returnFocus: RefObject<HTMLButtonElement | null>;
  /** Opens the official website, where every release can be downloaded. */
  onOpenWebsite: () => void;
}) {
  const { t } = useI18n();
  const { run, confirm, busy } = useUpdateRun(updates);
  const status = updates.status;
  const view = status && presentUpdate(status, desktopPlatform());
  const latest = status?.state === "up_to_date";
  return (
    <Dialog.Root open={open && view !== null} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          finalFocus={returnFocus}
          className="update-dialog w-[min(24rem,calc(100vw-2rem))] gap-4 p-5"
        >
          {view && (
            <>
              <div className="update-dialog-content" data-latest={latest}>
                {latest && (
                  <span className="update-dialog-mark" aria-hidden="true">
                    <img src={logoMarkUrl} alt="" />
                  </span>
                )}
                <div className="min-w-0">
                  <UpdateStatusContent
                    view={view}
                    refused={updates.refused}
                    showInstalled
                    title={
                      <Dialog.Title>
                        {view.title
                          ? t(view.title.id, view.title.values)
                          : t("updates.check")}
                      </Dialog.Title>
                    }
                  />
                </div>
              </div>
              <div className="flex flex-wrap justify-end gap-2">
                {view.dismiss && (
                  <Dialog.Close render={<Button variant="secondary" />}>
                    {t(view.dismiss)}
                  </Dialog.Close>
                )}
                {view.website && (
                  <Dialog.Close
                    render={<Button variant="secondary" />}
                    onClick={onOpenWebsite}
                  >
                    {t("updates.website")}
                    <Icon name="external-link" />
                  </Dialog.Close>
                )}
                {view.action && (
                  <Button
                    type="button"
                    variant={
                      view.action.action === "cancel" ? "secondary" : "primary"
                    }
                    disabled={busy}
                    onClick={() => run(view.action!.action)}
                  >
                    {t(view.action.label)}
                  </Button>
                )}
              </div>
            </>
          )}
          {confirm}
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
