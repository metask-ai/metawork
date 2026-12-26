import type { ExecutionStatus } from "../../contracts/contracts.ts";
import { Button } from "../../components/ui/button.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";

/**
 * Why no Task can run now, over the conversation: the execution process will
 * not run as this window starts it. A restart is offered only where the user
 * can first put right what is wrong; otherwise MetaWork has to be reopened.
 */
export function ExecutionRefused({
  execution,
  disabled,
  onRestart,
}: {
  execution: ExecutionStatus;
  disabled: boolean;
  onRestart: () => void;
}) {
  const { t } = useI18n();
  const { refusal, restartAvailable } = execution;
  if (refusal === undefined) return null;
  return (
    <section className="shared-task-banner" data-tone="warning">
      <Icon name="warning" />
      <div className="shared-task-banner-text" role="status">
        <p>{t(`run.execution_refused.${refusal}`)}</p>
        <p>{t(`run.execution_refused.${refusal}_help`)}</p>
      </div>
      {refusal === "shared_folder_moved" && restartAvailable && (
        <Button
          type="button"
          size="sm"
          variant="secondary"
          title={t("run.restart_execution_help")}
          disabled={disabled}
          onClick={onRestart}
        >
          {t("run.restart_execution")}
        </Button>
      )}
    </section>
  );
}
