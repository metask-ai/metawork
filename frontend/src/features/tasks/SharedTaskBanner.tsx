import { useEffect, useRef, useState } from "react";
import type {
  AppSnapshot,
  SharedTaskAction,
  TaskSummary,
  TaskView,
} from "../../contracts/contracts.ts";
import { AlertDialog } from "../../components/ui/alert-dialog.tsx";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useSharedActions } from "./hooks/shared-actions.ts";
import { useTaskListContext } from "./hooks/task-list.ts";
import {
  sharedArchiveRefusal,
  sharedBanner,
  sharedNotes,
  sharedProductMessage,
  type SharedBannerAction,
} from "./shared-task.ts";

/**
 * Who has the conversation this Task shares, over the conversation itself,
 * and what can be done about it. The Host decides both: this shows them and
 * sends what the user chose. A Task that shares nothing has no banner, but is
 * told once that it stopped sharing, and from then on where it is saved.
 */
export function SharedTaskBanner({
  task,
  summary,
  folder,
}: {
  task: TaskView | null;
  /** What the Host says of the shared folder while it is not in use. */
  folder?: AppSnapshot["sharedFolder"];
  /** The Task's entry in the list, which tells of its last archive. */
  summary?: TaskSummary;
}) {
  const { t } = useI18n();
  const actions = useSharedActions();
  const { unavailable } = useHostSession();
  const { requestDeletion } = useTaskListContext();
  const [askingCopy, setAskingCopy] = useState(false);
  const [now, setNow] = useState(() => Date.now());
  const cancel = useRef<HTMLButtonElement>(null);
  const sharing = task?.sharing;
  const banner = sharing ? sharedBanner(sharing, folder) : null;
  const sinceMs = banner?.sinceMs;
  useEffect(() => {
    if (sinceMs === undefined) return;
    setNow(Date.now());
    const timer = window.setInterval(() => setNow(Date.now()), 1000);
    return () => window.clearInterval(timer);
  }, [sinceMs]);
  // The question belongs to one Task and to what it was asked about.
  const copyOffered =
    banner?.actions.some(({ action }) => action === "open_from_copy") ?? false;
  useEffect(() => setAskingCopy(false), [task?.id, copyOffered]);
  if (!task) return null;
  const act = (action: SharedTaskAction) => actions.act(task.id, action);
  const dismiss = (
    <Button
      type="button"
      size="icon"
      variant="ghost"
      aria-label={t("common.close")}
      disabled={unavailable}
      onClick={() => act("dismiss")}
    >
      <Icon name="close" />
    </Button>
  );
  if (!sharing) {
    // Read where it was written. Of what nobody knows who wrote it, nothing is
    // said to be there.
    const theirs = task.sharedSegments?.items.some(
      ({ kind }) => kind === "metacodes",
    );
    if (task.sharingEnded || task.sharingOutgrown)
      return (
        <section className="shared-task-banner" data-tone="info">
          <Icon name="info" />
          <div className="shared-task-banner-text" role="status">
            <p>
              {t(task.sharingOutgrown ? "shared.outgrown" : "shared.ended")}
            </p>
            {task.sharingOutgrown && theirs && (
              <p>{t("shared.outgrown_theirs")}</p>
            )}
          </div>
          {dismiss}
        </section>
      );
    return task.savedHereOnly ? (
      <p className="projection-note">{t("shared.saved_here_only")}</p>
    ) : null;
  }
  const choose = (action: SharedBannerAction) => {
    if (action === "open_from_copy") return setAskingCopy(true);
    // The list's own confirmation asks before anything is deleted.
    if (action === "delete") return summary && requestDeletion(summary);
    if (action === "keep_unshared") return actions.keepUnshared(task.id);
    act(action);
  };
  const archiveRefusal = sharedArchiveRefusal(summary?.sharedCopy);
  const notes = sharedNotes(sharing);
  const seconds =
    sinceMs === undefined ? 0 : Math.max(0, Math.floor((now - sinceMs) / 1000));
  const values = {
    product: t(sharedProductMessage[sharing.product]),
    elapsed:
      seconds < 1
        ? t("shared.elapsed_now")
        : seconds < 60
          ? t("shared.elapsed_seconds", { count: seconds })
          : t("shared.elapsed_minutes", { count: Math.floor(seconds / 60) }),
    ...banner?.values,
  };
  // Whoever wrote may have let go since, and is then named by what it wrote.
  const noteValues = {
    product: t(
      sharedProductMessage[sharing.content?.writer ?? sharing.product],
    ),
  };
  const confirming = sharing.takeover === "confirming";
  const question = confirming
    ? {
        title: t("shared.wakeups_title"),
        body: t("shared.wakeups_body", { ...values, count: sharing.wakeups }),
        confirm: t("shared.wakeups_confirm"),
      }
    : {
        title: t("shared.open_from_copy_title"),
        body: t("shared.open_from_copy_body"),
        confirm: t("shared.open_from_copy_confirm"),
      };
  return (
    <>
      {banner && (
        <section className="shared-task-banner" data-tone={banner.tone}>
          <Icon name={banner.tone === "warning" ? "warning" : "info"} />
          <div className="shared-task-banner-text" role="status">
            <p>{t(banner.id, values)}</p>
            {banner.detail && <p>{t(banner.detail, values)}</p>}
            {banner.takeOverNote && banner.actions.length > 0 && (
              <p className="shared-task-banner-note">
                {t("shared.continue_here_note", values)}
              </p>
            )}
          </div>
          {banner.actions.map(({ action, id, disabled }) => (
            <Button
              key={action}
              type="button"
              size="sm"
              variant="secondary"
              disabled={unavailable || disabled}
              onClick={() => choose(action)}
            >
              {t(id)}
            </Button>
          ))}
        </section>
      )}
      {notes.length > 0 && (
        <section className="shared-task-banner" data-tone="info">
          <Icon name="info" />
          <div className="shared-task-banner-text" role="status">
            {notes.map((note) => (
              <p key={note}>{t(note, noteValues)}</p>
            ))}
          </div>
          {dismiss}
        </section>
      )}
      {archiveRefusal && (
        <section className="shared-task-banner" data-tone="warning">
          <Icon name="warning" />
          <div className="shared-task-banner-text" role="status">
            <p>{t(archiveRefusal, values)}</p>
          </div>
        </section>
      )}
      <AlertDialog.Root
        open={confirming || askingCopy}
        onOpenChange={(open) => {
          if (open) return;
          if (confirming) act("cancel");
          else setAskingCopy(false);
        }}
      >
        <AlertDialog.Portal>
          <AlertDialog.Backdrop />
          <AlertDialog.Popup initialFocus={() => cancel.current ?? false}>
            <AlertDialog.Title>{question.title}</AlertDialog.Title>
            <AlertDialog.Description>{question.body}</AlertDialog.Description>
            <div className="delete-confirmation-actions">
              <Button
                ref={cancel}
                type="button"
                variant="secondary"
                onClick={() =>
                  confirming ? act("cancel") : setAskingCopy(false)
                }
              >
                {t("common.cancel")}
              </Button>
              <Button
                type="button"
                disabled={unavailable}
                onClick={() => {
                  if (confirming) return act("confirm");
                  setAskingCopy(false);
                  act("open_from_copy");
                }}
              >
                {question.confirm}
              </Button>
            </div>
          </AlertDialog.Popup>
        </AlertDialog.Portal>
      </AlertDialog.Root>
    </>
  );
}
