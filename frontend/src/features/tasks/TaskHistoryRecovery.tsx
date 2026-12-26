import type { AppSnapshot } from "../../contracts/contracts.ts";
import { ConfirmationNotice } from "../../components/ConfirmationNotice.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useTaskListContext } from "./hooks/task-list.ts";

/**
 * The Task list's notice that the saved Task history cannot be used, with
 * the recovery the Host offers for it: none the first time the history could
 * not be read, since a restart usually ends that. Where nobody can tell
 * whether the last change was saved, the Host replaces nothing: it reads the
 * history again at once instead of waiting for its next turn to do so. Each
 * of the two has its own notice: once the health passes from one to the other,
 * what was open or said for the earlier is gone. A degraded history, or none,
 * shows nothing here.
 */
export function TaskHistoryRecovery({
  capabilities,
  revision,
}: {
  capabilities: Pick<
    AppSnapshot["capabilities"],
    "taskHistoryPersistenceHealth" | "taskHistoryRecoveryAvailable"
  >;
  /** The snapshot revision the person sees: the recovery is bound to it. */
  revision: string;
}) {
  const { t } = useI18n();
  const { unavailable } = useHostSession();
  const { recoverHistory } = useTaskListContext();
  const health = capabilities.taskHistoryPersistenceHealth;
  const recoverable = capabilities.taskHistoryRecoveryAvailable;
  if (health === "ready" || health === "degraded" || health === "unavailable")
    return null;
  if (health === "outcome_unknown")
    return (
      <ConfirmationNotice
        key="recheck"
        className="task-persistence-error"
        message={t("task.persistence.outcome_unknown")}
        actionLabel={t("persistence.recheck.action")}
        dialogTitle={t("persistence.recheck.title")}
        dialogDescription={t("persistence.recheck.body")}
        cancelLabel={t("persistence.recovery.cancel")}
        confirmLabel={t("persistence.recheck.confirm")}
        pendingLabel={t("persistence.recheck.running")}
        failureMessage={t("persistence.recheck.failed")}
        actionAvailable={recoverable}
        disabled={unavailable}
        onConfirm={() => recoverHistory(revision, "recheck")}
      />
    );
  return (
    <ConfirmationNotice
      key="replace"
      className="task-persistence-error"
      message={t(
        health === "read_failed" && recoverable
          ? "task.persistence.read_failed_again"
          : `task.persistence.${health}`,
      )}
      detail={t("persistence.recovery.original_retained")}
      actionLabel={t("persistence.recovery.action")}
      dialogTitle={t("persistence.recovery.task.title")}
      dialogDescription={t(
        // Only these replace a history whose Tasks are not in the list.
        health === "read_failed" || health === "corrupt"
          ? "persistence.recovery.task.body_unread"
          : "persistence.recovery.task.body",
      )}
      cancelLabel={t("persistence.recovery.cancel")}
      confirmLabel={t("persistence.recovery.confirm")}
      pendingLabel={t("persistence.recovery.running")}
      failureMessage={t("persistence.recovery.failed")}
      actionAvailable={recoverable}
      disabled={unavailable}
      onConfirm={() => recoverHistory(revision)}
    />
  );
}
