import type { UpdateView } from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";
import type { useUpdateActions } from "./update-actions.ts";

export function UpdateButtons({
  updates,
  actions,
}: {
  updates: UpdateView;
  actions: ReturnType<typeof useUpdateActions>;
}) {
  const { t } = useI18n();
  const downloading = updates.installState === "downloading";
  const ready =
    updates.installState === "ready" ||
    updates.installError === "launch_failed";
  return (
    <>
      {updates.installAvailable && (
        <Button
          disabled={
            downloading
              ? actions.browserDisabled
              : actions.busy || actions.checking
          }
          onClick={() =>
            void actions.act(
              downloading ? "cancel" : ready ? "restart" : "install",
            )
          }
        >
          {t(
            downloading
              ? "updates.cancel_download"
              : ready
                ? "updates.restart_to_install"
                : "updates.install",
          )}
        </Button>
      )}
      <Button
        variant="secondary"
        disabled={actions.browserDisabled}
        onClick={() => void actions.downloadInBrowser()}
      >
        {t("updates.download")}
      </Button>
    </>
  );
}
