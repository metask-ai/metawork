import { Button } from "../../components/ui/button.tsx";
import { Dialog } from "../../components/ui/dialog.tsx";
import { Input } from "../../components/ui/input.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useTaskListContext } from "./hooks/task-list.ts";

/**
 * The rename of a Task, over the page: open while the Task list has a
 * rename, busy while it is in flight.
 */
export function TaskRenameDialog() {
  const { t } = useI18n();
  const { rename } = useTaskListContext();
  const renameEditor = rename.editor;
  const renamePending = rename.pending;
  const { unavailable: appMutationDisabled } = useHostSession();
  return (
    <Dialog.Root
      open={renameEditor !== null}
      onOpenChange={(open) => !open && rename.close()}
    >
      <Dialog.Portal>
        <Dialog.Backdrop />
        <Dialog.Popup
          initialFocus={() => {
            rename.input.current?.select();
            return rename.input.current ?? false;
          }}
        >
          <Dialog.Title>{t("task.rename_title")}</Dialog.Title>
          <form
            className="grid gap-4"
            aria-busy={renamePending}
            onSubmit={(event) => {
              event.preventDefault();
              void rename.submit();
            }}
          >
            <div className="grid gap-2">
              <label
                htmlFor="task-rename-name"
                className="text-[length:var(--text-control)]"
              >
                {t("task.rename_name")}
              </label>
              <Input
                id="task-rename-name"
                ref={rename.input}
                maxLength={120}
                value={renameEditor?.draft ?? ""}
                disabled={renamePending}
                aria-describedby={
                  renameEditor?.message ? "task-rename-error" : undefined
                }
                onChange={(event) => rename.setDraft(event.target.value)}
                onCompositionStart={() => {
                  rename.composing.current = true;
                }}
                onCompositionEnd={() => {
                  rename.composing.current = false;
                }}
                onKeyDown={(event) => {
                  if (
                    (event.key === "Enter" || event.key === "Escape") &&
                    (rename.composing.current || event.nativeEvent.isComposing)
                  ) {
                    event.preventDefault();
                    event.stopPropagation();
                  }
                }}
              />
            </div>
            {renameEditor?.message && (
              <p
                id="task-rename-error"
                role="alert"
                className="text-sm text-(--ui-content-error)"
              >
                {t(renameEditor.message)}
              </p>
            )}
            <div className="flex justify-end gap-2">
              <Button
                type="button"
                variant="secondary"
                disabled={renamePending}
                onClick={rename.close}
              >
                {t("common.cancel")}
              </Button>
              <Button
                type="submit"
                disabled={
                  renamePending ||
                  appMutationDisabled ||
                  !renameEditor?.draft.trim()
                }
              >
                {t(renamePending ? "common.saving" : "common.save")}
              </Button>
            </div>
          </form>
        </Dialog.Popup>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
