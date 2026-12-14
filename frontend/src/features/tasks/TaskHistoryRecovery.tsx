import type { AppSnapshot } from "../../contracts/contracts.ts";
import { ConfirmationNotice } from "../../components/ConfirmationNotice.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useTaskListContext } from "./hooks/task-list.ts";

/**
 * The Task list's notice that the saved Task history cannot be used, with
 * the recovery the Host offers for it. A degraded history, or none, shows
 * nothing here.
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
  if (health === "ready" || health === "degraded" || health === "unavailable")
    return null;
  return (
    <ConfirmationNotice
      className="task-persistence-error"
      message={t(`task.persistence.${health}`)}
      detail={t("persistence.recovery.original_retained")}
      actionLabel={t("persistence.recovery.action")}
      dialogTitle={t("persistence.recovery.task.title")}
      dialogDescription={t("persistence.recovery.task.body")}
      cancelLabel={t("persistence.recovery.cancel")}
      confirmLabel={t("persistence.recovery.confirm")}
      pendingLabel={t("persistence.recovery.running")}
      failureMessage={t("persistence.recovery.failed")}
      actionAvailable={capabilities.taskHistoryRecoveryAvailable}
      disabled={unavailable}
      onConfirm={() => recoverHistory(revision)}
    />
  );
}
