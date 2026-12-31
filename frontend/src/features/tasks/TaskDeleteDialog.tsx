import { useRef } from "react";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";
import {
  sharedDeletionRefusalMessageId,
  taskActionBlockerMessageId,
} from "../../i18n/formatters.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useTaskListContext } from "./hooks/task-list.ts";

/**
 * The confirmation of a Task's deletion, over the page or Settings: shown
 * while the Task list has a deletion to confirm and the Task is listed.
 */
export function TaskDeleteDialog() {
  const { t } = useI18n();
  const { deletion } = useTaskListContext();
  const { unavailable: appMutationDisabled } = useHostSession();
  const deleteCancel = useRef<HTMLButtonElement>(null);
  const deleteTarget = deletion.target;
  if (!deleteTarget) return null;
  const refusal = deleteTarget.sharedCopy?.refused;
  return (
    <AlertDialog.Root
      open={deletion.open}
      onOpenChange={(open) => !open && deletion.close()}
    >
      <AlertDialog.Portal>
        <AlertDialog.Backdrop />
        <AlertDialog.Popup initialFocus={() => deleteCancel.current ?? false}>
          <AlertDialog.Title id="task-delete-title">
            {t("task.delete_confirm_title", { title: deleteTarget.title })}
          </AlertDialog.Title>
          <AlertDialog.Description id="task-delete-description">
            {t("task.delete_confirm_body")}
            {deleteTarget.sharedCopy?.published &&
              ` ${t("task.delete_confirm_shared")}`}
          </AlertDialog.Description>
          {refusal?.change === "delete" ? (
            <p role="alert">{t(sharedDeletionRefusalMessageId(refusal.why))}</p>
          ) : (
            deletion.error && <p role="alert">{t(deletion.error)}</p>
          )}
          <div className="delete-confirmation-actions">
            <Button
              autoFocus
              type="button"
              variant="secondary"
              size="md"
              ref={deleteCancel}
              onClick={deletion.close}
            >
              {t("common.cancel")}
            </Button>
            <Button
              type="button"
              variant="danger"
              size="md"
              disabled={
                appMutationDisabled ||
                deletion.pending ||
                deleteTarget.deleteBlocker !== null
              }
              title={
                deleteTarget.deleteBlocker
                  ? t(taskActionBlockerMessageId(deleteTarget.deleteBlocker))
                  : undefined
              }
              onClick={() => void deletion.confirm()}
            >
              {t(
                deleteTarget.activeOperation
                  ? "task.stop_and_delete"
                  : "task.delete",
              )}
            </Button>
          </div>
        </AlertDialog.Popup>
      </AlertDialog.Portal>
    </AlertDialog.Root>
  );
}
