import type { RefObject } from "react";

import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { useI18n } from "../../i18n/context.ts";
import { UpdateStatusSection } from "./UpdateStatusSection.tsx";
import type { Updates } from "./update-model.ts";

/** What a "check for updates" the person asked for found, as it goes. */
export function CheckForUpdatesDialog({
  open,
  onOpenChange,
  updates,
  returnFocus,
}: {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  updates: Updates;
  returnFocus: RefObject<HTMLButtonElement | null>;
}) {
  const { t } = useI18n();
  const status = updates.status;
  return (
    <Dialog.Root open={open && status !== null} onOpenChange={onOpenChange}>
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          finalFocus={returnFocus}
          className="w-[min(22rem,calc(100vw-2rem))] gap-3 p-5"
        >
          <Dialog.Title>{t("updates.check")}</Dialog.Title>
          {status && <UpdateStatusSection updates={updates} status={status} />}
          <div className="mt-2 flex flex-wrap justify-end gap-2">
            <Dialog.Close render={<Button variant="secondary" />}>
              {t("common.ok")}
            </Dialog.Close>
          </div>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
