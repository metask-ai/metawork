import { useState } from "react";
import { Switch } from "../../components/ui/switch.tsx";
import type { AppSnapshot } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

/**
 * The General section's one row about sharing new Tasks with MetaCodes: the
 * person's switch, and under it the folder they are kept in too and what that
 * means, or why they are not and what makes the next ones shared. The Host says
 * which, the switch included; until it does there is no row.
 */
export function SharedFolderSetting({
  shared,
  notShared,
  disabled,
  onShareNewTasks,
}: {
  shared: AppSnapshot["newTasksShared"];
  notShared: AppSnapshot["newTasksNotShared"];
  disabled: boolean;
  /** False when the Host could not record it. */
  onShareNewTasks: (share: boolean) => Promise<boolean>;
}) {
  const { t } = useI18n();
  const [saving, setSaving] = useState(false);
  const [failed, setFailed] = useState(false);
  const told = shared ?? notShared;
  if (!told) return null;
  const { path } = told;
  const change = async (share: boolean) => {
    setSaving(true);
    setFailed(false);
    const saved = await onShareNewTasks(share).catch(() => false);
    setSaving(false);
    setFailed(!saved);
  };
  return (
    <div className="settings-row">
      <div className="settings-automatic-root-copy">
        <span className="settings-row-label" id="share-new-tasks">
          {t("settings.share_new_tasks.title")}
        </span>
        <div id="share-new-tasks-state">
          {notShared && notShared.reason !== "turned_off" && (
            <p>
              {t(
                // Where MetaCodes keeps its own elsewhere, the folder itself
                // is fine.
                notShared.reason === "metacodes_elsewhere" ||
                  notShared.reason === "metacodes_fell_back"
                  ? "settings.new_tasks_not_shared.title"
                  : "settings.shared_folder.unusable",
              )}
            </p>
          )}
          <p>
            {t(
              !notShared
                ? "settings.shared_folder.summary"
                : // The folder this run cannot use has no place to name.
                  notShared.reason === "turned_off" && path === null
                  ? "settings.new_tasks_not_shared.turned_off_unplaced"
                  : `settings.new_tasks_not_shared.${notShared.reason}`,
            )}
          </p>
        </div>
        {path !== null && (
          <div className="settings-automatic-root-value">
            <code className="settings-automatic-root-location" title={path}>
              {path}
            </code>
          </div>
        )}
        {notShared ? (
          <p>{t(`settings.new_tasks_not_shared.${notShared.reason}_help`)}</p>
        ) : (
          <>
            <p>{t("settings.shared_folder.keys")}</p>
            <p>{t("settings.shared_folder.help")}</p>
          </>
        )}
        {failed && (
          <p className="settings-automatic-root-error" role="alert">
            {t("settings.share_new_tasks.not_saved")}
          </p>
        )}
      </div>
      <Switch.Root
        className="mt-0.5 h-4 w-7 shrink-0 self-start data-checked:bg-(--metask-state-complete)"
        aria-labelledby="share-new-tasks"
        aria-describedby="share-new-tasks-state"
        checked={notShared?.reason !== "turned_off"}
        disabled={disabled || saving}
        onCheckedChange={(share) => void change(share)}
      >
        <Switch.Thumb className="size-3 data-checked:translate-x-3" />
      </Switch.Root>
    </div>
  );
}
