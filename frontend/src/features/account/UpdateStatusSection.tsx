import { useRef, useState, type ReactNode } from "react";

import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Spinner } from "../../components/ui/spinner.tsx";
import { useI18n } from "../../i18n/context.ts";
import { restartInterruptsMessageId } from "../../i18n/formatters.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { useStore } from "../../stores/react/use-store.ts";
import {
  refusedMessage,
  type UpdateAction,
  type UpdatePresentation,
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
 * Runs what a state offers. A restart while tasks are running asks first:
 * `confirm` is that question, to render beside the button.
 */
export function useUpdateRun(updates: Updates) {
  const { locale, t } = useI18n();
  const running = useRunningTaskCount();
  const [confirmRestart, setConfirmRestart] = useState(false);
  const later = useRef<HTMLButtonElement>(null);
  const busy = updates.pending !== null;

  function run(chosen: UpdateAction) {
    if (chosen === "restart" && running > 0) {
      setConfirmRestart(true);
      return;
    }
    updates.act(chosen);
  }

  const confirm = (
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
              {t("updates.later")}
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
  );
  return { run, confirm, busy };
}

/**
 * What the updater's state says: its title (placed by the surface, a
 * dialog title or a status line), text and small print in a live region;
 * a checking indicator; a download's progress, which is not announced; and
 * the line for an action the SDK refused. `showInstalled` adds the line
 * naming the installed version, where the surface does not show it.
 */
export function UpdateStatusContent({
  view,
  title,
  refused,
  showInstalled,
}: {
  view: UpdatePresentation;
  title: ReactNode;
  refused: UpdateAction | null;
  showInstalled: boolean;
}) {
  const { t } = useI18n();
  return (
    <>
      <div className="update-status" role="status" aria-live="polite">
        {title && (
          <div className="update-status-title">
            {view.checking && (
              <Spinner role="presentation" aria-label={undefined} aria-hidden />
            )}
            {title}
          </div>
        )}
        {view.body && <p>{t(view.body.id, view.body.values)}</p>}
        {showInstalled && view.installed && (
          <p>{t(view.installed.id, view.installed.values)}</p>
        )}
        {view.detail && <small>{t(view.detail.id, view.detail.values)}</small>}
      </div>
      {view.progress !== null && (
        <div className="update-progress">
          <div
            className="update-progress-track"
            role="progressbar"
            aria-label={t("updates.progress_label")}
            aria-valuemin={0}
            aria-valuemax={100}
            aria-valuenow={view.progress}
          >
            <span style={{ width: `${view.progress}%` }} />
          </div>
          <span aria-hidden="true">
            {t("updates.percent", { percent: String(view.progress) })}
          </span>
        </div>
      )}
      {refused && (
        <p className="about-update-error" role="alert">
          {t(refusedMessage(refused))}
        </p>
      )}
    </>
  );
}
