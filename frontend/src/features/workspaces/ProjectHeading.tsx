import type { ReactNode } from "react";
import type { WorkspaceView } from "../../contracts/contracts.ts";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { useI18n } from "../../i18n/context.ts";
import { useHostSession } from "../../services/react/host.tsx";
import { feedbackStore } from "../../stores/feedback.ts";
import { useStore } from "../../stores/react/use-store.ts";
import { useProjectCommands } from "./hooks.ts";
import { WorkspaceRemovalMenu } from "./WorkspaceRemovalMenu.tsx";

/**
 * A project's heading in the Task list, with its menu (folder, pin,
 * removal) sending through the Host, and the pin's feedback below it.
 */
export function ProjectHeading({
  workspace,
  onNewTask,
  children,
}: {
  workspace: WorkspaceView;
  /** Opens a new task's draft in the project: the app's navigation. */
  onNewTask: () => void;
  /** The heading the Task list renders. */
  children: ReactNode;
}) {
  const { t } = useI18n();
  const { unavailable } = useHostSession();
  const commands = useProjectCommands();
  const pinFeedback = useStore(
    feedbackStore,
    (state) => state.entries[`workspace:pin:${workspace.id}`],
  );
  return (
    <>
      <WorkspaceRemovalMenu
        workspace={workspace}
        pinned={workspace.projectPinned}
        onTogglePin={() =>
          void commands.setPinned(workspace, !workspace.projectPinned)
        }
        openDisabled={unavailable}
        onNewTask={onNewTask}
        onOpen={() => commands.open(workspace)}
        onRemove={() => commands.remove(workspace)}
      >
        {children}
      </WorkspaceRemovalMenu>
      {pinFeedback?.tone === "attention" && !pinFeedback.dismissed ? (
        <>
          <p role="status" className="task-list-empty">
            {t(pinFeedback.id, pinFeedback.values)}
          </p>
          {pinFeedback.diagnostic && (
            <DiagnosticDisclosure label={t("feedback.details")}>
              <pre className="feedback-notice-details">
                {pinFeedback.diagnostic}
              </pre>
            </DiagnosticDisclosure>
          )}
        </>
      ) : null}
    </>
  );
}
