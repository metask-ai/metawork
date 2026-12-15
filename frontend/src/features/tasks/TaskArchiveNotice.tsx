import { ArchiveNotice } from "./ArchiveNotice.tsx";
import { useTaskListContext } from "./hooks/task-list.ts";

/**
 * The notice of the Task list's last archive, with its undo. After an undo
 * focus goes to the Composer if it writes to the restored Task, which the
 * app says through `focusComposer`, and to the Task's entry otherwise.
 */
export function TaskArchiveNotice({
  focusComposer,
}: {
  /** Focuses the Composer if it writes to the Task; answers whether so. */
  focusComposer(taskId: string): boolean;
}) {
  const { notice } = useTaskListContext();
  const archiveNotice = notice.value;
  if (!archiveNotice) return null;
  return (
    <ArchiveNotice
      key={archiveNotice.id}
      notice={archiveNotice}
      disabled={notice.disabled}
      onDismiss={notice.dismiss}
      onUndo={() => {
        const taskId = archiveNotice.taskId;
        void notice.undo()?.then(() =>
          window.requestAnimationFrame(() => {
            if (!focusComposer(taskId))
              document
                .querySelector<HTMLElement>(
                  `[data-task-id="${CSS.escape(taskId)}"]`,
                )
                ?.focus();
          }),
        );
      }}
    />
  );
}
