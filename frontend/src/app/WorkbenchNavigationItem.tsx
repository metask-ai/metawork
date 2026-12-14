import { Icon } from "../components/ui/Icon.tsx";
import { Tooltip } from "../components/ui/tooltip.tsx";
import type { AppSnapshot } from "../contracts/contracts.ts";
import { useI18n } from "../i18n/context.ts";
import { useHostSession } from "../services/react/host.tsx";
import { useStore } from "../stores/react/use-store.ts";
import { snapshotStore } from "../stores/snapshot.ts";

/**
 * Tasks waiting for a person to answer a permission request: the Host's
 * `attention` signal, which a request under automatic review never has.
 */
export function tasksAwaitingApproval(snapshot: AppSnapshot | null): number {
  if (!snapshot) return 0;
  let count = 0;
  for (const task of snapshot.taskIndex)
    if (task.signal === "attention") count += 1;
  return count;
}

function countLabel(count: number) {
  return count > 99 ? "99+" : String(count);
}

/**
 * The primary navigation's Workbench item. Its badge counts the Tasks that
 * wait for a person's approval, so they show from every page, Plugins and
 * Scheduled tasks included, where the Task list is out of sight. While the
 * session cannot show Host state, as the Task list's signals, it shows none.
 */
export function WorkbenchNavigationItem({
  active,
  onOpen,
}: {
  active: boolean;
  onOpen: () => void;
}) {
  const { t } = useI18n();
  const { unavailable } = useHostSession();
  const waiting = useStore(snapshotStore, tasksAwaitingApproval);
  const count = unavailable ? 0 : waiting;
  return (
    <Tooltip.Root>
      <Tooltip.Trigger
        type="button"
        className="primary-navigation-item focus-ring"
        aria-label={
          count > 0
            ? t("navigation.workbench_waiting", { count })
            : t("app.workbench")
        }
        aria-current={active ? "page" : undefined}
        onClick={onOpen}
      >
        <Icon name="workbench" />
        <span className="primary-navigation-label" aria-hidden="true">
          {t("app.workbench")}
        </span>
        {count > 0 && (
          <span
            className="inbox-unread-badge primary-navigation-unread"
            data-badge="approval"
            aria-hidden="true"
          >
            {countLabel(count)}
          </span>
        )}
      </Tooltip.Trigger>
      <Tooltip.Portal>
        <Tooltip.Positioner side="right">
          <Tooltip.Popup>{t("app.workbench")}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}
