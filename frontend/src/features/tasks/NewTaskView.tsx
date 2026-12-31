import type { ReactNode } from "react";
import { InteractiveBrandLogo } from "./InteractiveBrandLogo.tsx";

import { useI18n } from "../../i18n/context.ts";
import {
  CapabilityStarterCards,
  type CapabilityStarterProps,
} from "./CapabilityStarterCards.tsx";

export function TaskWorkspace({
  newTask,
  taskContent,
  composer,
  starterConfig,
}: {
  newTask: boolean;
  taskContent?: ReactNode;
  composer: ReactNode;
  starterConfig?: CapabilityStarterProps;
}) {
  const { t } = useI18n();
  return (
    <div className={newTask ? "new-task-scroll" : "task-workspace"}>
      <section className={newTask ? "new-task-view" : "task-workspace"}>
        <div className={newTask ? "new-task-content" : "task-workspace"}>
          {newTask ? (
            <div className="new-task-upper">
              <div className="new-task-hero">
                <InteractiveBrandLogo />
                <h2 className="new-task-greeting">{t("task.empty_title")}</h2>
              </div>
              {starterConfig && <CapabilityStarterCards {...starterConfig} />}
            </div>
          ) : (
            taskContent
          )}
          {composer}
        </div>
      </section>
    </div>
  );
}
