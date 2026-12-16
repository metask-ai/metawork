import { useRef, useState } from "react";

import type { UpdateStatus } from "../../contracts/update-status.ts";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";
import { restartInterruptsMessageId } from "../../i18n/formatters.ts";
import { desktopPlatform } from "../../platform/keyboard.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { useStore } from "../../stores/react/use-store.ts";
import {
  presentUpdate,
  refusedMessage,
  type UpdateAction,
  type Updates,
} from "./update-model.ts";

/** Tasks with a Run in progress: what a restart would interrupt. */
function useRunningTaskCount() {
  return useStore(
    snapshotStore,
    (snapshot) =>
      snapshot?.taskIndex.filter((task) => task.currentRunPhase !== null)
        .length ?? 0,
  );
}

/**
 * The updater's status line, its small print, a refused action's line, and
 * the one button the state offers ("check for updates" where it offers
 * none). A restart while tasks are running asks first.
 */
export function UpdateStatusSection({
  updates,
  status,
}: {
  updates: Updates;
  status: UpdateStatus;
}) {
  const { locale, t } = useI18n();
  const running = useRunningTaskCount();
  const [confirmRestart, setConfirmRestart] = useState(false);
  const later = useRef<HTMLButtonElement>(null);
  const view = presentUpdate(status, desktopPlatform());
  const busy = updates.pending !== null;
  const action: { action: UpdateAction; label: string } | null = view.action
    ? { action: view.action.action, label: t(view.action.label) }
    : view.canCheck
      ? { action: "check", label: t("updates.check") }
      : null;

  function run(chosen: UpdateAction) {
    if (chosen === "restart" && running > 0) {
      setConfirmRestart(true);
      return;
    }
    updates.act(chosen);
  }

  return (
    <>
      <div className="about-update-status" role="status" aria-live="polite">
        {view.message && <p>{t(view.message.id, view.message.values)}</p>}
        {view.detail && <small>{t(view.detail.id, view.detail.values)}</small>}
      </div>
      {updates.refused && (
        <p className="about-update-error" role="alert">
          {t(refusedMessage(updates.refused))}
        </p>
      )}
      {action && (
        <div className="about-update-actions">
          <Button
            type="button"
            size="md"
            variant={action.action === "check" ? "secondary" : "primary"}
            disabled={busy}
            onClick={() => run(action.action)}
          >
            {action.label}
          </Button>
        </div>
      )}
      <AlertDialog.Root open={confirmRestart} onOpenChange={setConfirmRestart}>
        <AlertDialog.Portal>
          <AlertDialog.Backdrop />
          <AlertDialog.Popup initialFocus={later}>
            <AlertDialog.Title>
              {t("updates.restart_confirm_title")}
            </AlertDialog.Title>
            <AlertDialog.Description>
              {t(restartInterruptsMessageId(locale, running), {
                count: String(running),
              })}
            </AlertDialog.Description>
            <div className="flex justify-end gap-2">
              <AlertDialog.Close
                ref={later}
                render={<Button variant="secondary" />}
              >
                {t("updates.restart_later")}
              </AlertDialog.Close>
              <AlertDialog.Close
                render={<Button variant="danger" />}
                disabled={busy}
                onClick={() => updates.act("restart")}
              >
                {t("updates.restart_confirm")}
              </AlertDialog.Close>
            </div>
          </AlertDialog.Popup>
        </AlertDialog.Portal>
      </AlertDialog.Root>
    </>
  );
}
