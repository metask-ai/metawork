import type { AppSnapshot } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { ScheduledTasksPage } from "./ScheduledTasksPage.tsx";
import { useScheduledTaskCommands } from "./hooks.ts";

/**
 * The scheduled tasks page as the app mounts it: the page, its Host
 * commands and the session it may send them in.
 */
export function ScheduledTasks({
  snapshot,
  openTask,
}: {
  snapshot: AppSnapshot;
  openTask: (taskId: string) => void;
}) {
  const { t } = useI18n();
  const { unavailable: bridgeUnavailable } = useHostSession();
  const commands = useScheduledTaskCommands();
  return snapshot.scheduledTasks ? (
    <ScheduledTasksPage
      snapshot={{
        ...snapshot,
        scheduledTasks: snapshot.scheduledTasks,
      }}
      disabled={bridgeUnavailable || !snapshot.capabilities.scheduledTasks}
      bridgeUnavailable={bridgeUnavailable}
      onCreate={commands.create}
      onUpdate={commands.update}
      onSetEnabled={commands.setEnabled}
      onRunNow={commands.runNow}
      onDelete={commands.remove}
      onRecover={() => commands.recover(snapshot.revision)}
      onOpenTask={(taskId) => {
        const task = snapshot.taskIndex.find((item) => item.id === taskId);
        if (!task) return;
        openTask(taskId);
      }}
    />
  ) : (
    <p role="status" aria-busy="true">
      {t("common.loading")}
    </p>
  );
}
