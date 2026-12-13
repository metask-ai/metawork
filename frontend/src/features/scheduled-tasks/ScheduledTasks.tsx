import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { useNavigationActions } from "../../stores/react/navigation.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { snapshotStore } from "../../stores/snapshot.ts";
import { ScheduledTasksPage } from "./ScheduledTasksPage.tsx";
import { useScheduledTaskCommands } from "./hooks.ts";

/**
 * The scheduled tasks page as the app mounts it: the committed snapshot,
 * the session, the Host commands and the Task it may open.
 *
 * The page belongs to one connection generation. A new one shows a page of
 * its own, keyed by it, which is what clearing the snapshot at a generation
 * change already did whenever it rendered between the two generations. The
 * result of a command the old page sent never reaches it (hooks.ts).
 *
 * The page asks to open a Task with the `onOpenTask` of the render it acted
 * in: a result link at once, and Run now once the Host has confirmed the
 * Task it started and the view committed after it. The Task opens only if
 * the person is still where they acted, the same navigation place, and the
 * latest snapshot lists it. A Task that a schedule starts on its own is
 * never opened: nothing here asks.
 */
export function ScheduledTasks() {
  const { t } = useI18n();
  const snapshot = useStore(snapshotStore);
  const { generation, unavailable } = useHostSession();
  const navigation = useNavigationActions();
  const commands = useScheduledTaskCommands();
  // Where the person is as this render shows the page.
  const place = navigation.currentPlace();
  const scheduledTasks = snapshot?.scheduledTasks;
  return snapshot && scheduledTasks ? (
    <ScheduledTasksPage
      key={generation}
      snapshot={{ ...snapshot, scheduledTasks }}
      disabled={unavailable || !snapshot.capabilities.scheduledTasks}
      bridgeUnavailable={unavailable}
      onCreate={commands.create}
      onUpdate={commands.update}
      onSetEnabled={commands.setEnabled}
      onRunNow={commands.runNow}
      onDelete={commands.remove}
      onRecover={() => commands.recover(snapshot.revision)}
      onOpenTask={(taskId) => {
        // Moved since: to another page, Settings or search, even if back.
        if (navigation.currentPlace() !== place) return;
        const listed = snapshotStore
          .get()
          ?.taskIndex.some((item) => item.id === taskId);
        if (!listed) return;
        navigation.openTask(taskId);
      }}
    />
  ) : (
    <p role="status" aria-busy="true">
      {t("common.loading")}
    </p>
  );
}
