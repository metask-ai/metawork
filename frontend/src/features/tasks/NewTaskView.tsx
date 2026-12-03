import type { ReactNode } from "react";

import { useI18n } from "../../i18n/context.ts";
import {
  CapabilityStarterCards,
  type CapabilityStarterProps,
} from "./CapabilityStarterCards.tsx";
import { GoldenInfinityMark } from "./GoldenInfinityMark.tsx";

export function TaskWorkspace({
  newTask,
  taskContent,
  composer,
  pendingContent,
  starterConfig,
}: {
  newTask: boolean;
  taskContent?: ReactNode;
  composer: ReactNode;
  pendingContent?: ReactNode;
  starterConfig?: CapabilityStarterProps;
}) {
  const { t } = useI18n();
  return (
    <div className={newTask ? "new-task-scroll" : "task-workspace"}>
      <section className={newTask ? "new-task-view" : "task-workspace"}>
        <div className={newTask ? "new-task-content" : "task-workspace"}>
          {newTask ? (
            <div className="new-task-upper">
              <h2 className="sr-only">{t("task.empty_title")}</h2>
              <div className="new-task-hero">
                <GoldenInfinityMark />
              </div>
              {starterConfig && <CapabilityStarterCards {...starterConfig} />}
            </div>
          ) : (
            taskContent
          )}
          {newTask && pendingContent}
          {composer}
        </div>
      </section>
    </div>
  );
}
