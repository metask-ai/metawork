import type { AppSnapshot } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

/**
 * The General section's row that says new Tasks are not shared with
 * MetaCodes: why, which folder it is about, and what makes the next ones
 * shared. Only while the Host has something to show for it.
 */
export function NewTasksNotShared({
  notShared,
}: {
  notShared: NonNullable<AppSnapshot["newTasksNotShared"]>;
}) {
  const { t } = useI18n();
  const { reason, path } = notShared;
  return (
    <div className="settings-row">
      <div className="settings-automatic-root-copy">
        <span className="settings-row-label">
          {t("settings.new_tasks_not_shared.title")}
        </span>
        <p>{t(`settings.new_tasks_not_shared.${reason}`)}</p>
        {path !== null && (
          <div className="settings-automatic-root-value">
            <code className="settings-automatic-root-location" title={path}>
              {path}
            </code>
          </div>
        )}
        <p>{t(`settings.new_tasks_not_shared.${reason}_help`)}</p>
      </div>
    </div>
  );
}
