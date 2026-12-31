import { useState } from "react";
import { DiagnosticDisclosure } from "../../components/ui/DiagnosticDisclosure.tsx";
import { Switch } from "../../components/ui/switch.tsx";
import type { AppSnapshot } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

function sharingSummary(notShared: AppSnapshot["newTasksNotShared"]) {
  switch (notShared?.reason) {
    case undefined:
      return "settings.shared_folder.summary";
    case "turned_off":
      return "settings.new_tasks_not_shared.turned_off";
    case "metacodes_elsewhere":
    case "metacodes_fell_back":
      return "settings.new_tasks_not_shared.title";
    default:
      return "settings.shared_folder.unusable";
  }
}

/**
 * Only show the group once the Host reports the sharing state. The switch
 * can be on even when the folder is unavailable and new tasks stay local.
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
  const off = notShared?.reason === "turned_off";
  const change = async (share: boolean) => {
    setSaving(true);
    setFailed(false);
    const saved = await onShareNewTasks(share).catch(() => false);
    setSaving(false);
    setFailed(!saved);
  };
  return (
    <section className="settings-group" aria-labelledby="session-sharing-title">
      <h3 className="settings-group-label" id="session-sharing-title">
        {t("settings.session_sharing")}
      </h3>
      <div className="settings-preference-list">
        <div className="settings-row">
          <div className="settings-automatic-root-copy">
            <span className="settings-row-label" id="share-new-tasks">
              {t("settings.share_new_tasks.title")}
            </span>
            <p id="share-new-tasks-state">{t(sharingSummary(notShared))}</p>
            <DiagnosticDisclosure label={t("settings.share_new_tasks.details")}>
              {notShared && !off && (
                <p>{t(`settings.new_tasks_not_shared.${notShared.reason}`)}</p>
              )}
              {path !== null && (
                <code className="settings-automatic-root-location" title={path}>
                  {path}
                </code>
              )}
              <p>
                {t(
                  notShared
                    ? `settings.new_tasks_not_shared.${notShared.reason}_help`
                    : "settings.shared_folder.help",
                )}
              </p>
            </DiagnosticDisclosure>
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
            checked={!off}
            disabled={disabled || saving}
            onCheckedChange={(share) => void change(share)}
          >
            <Switch.Thumb className="size-3 data-checked:translate-x-3" />
          </Switch.Root>
        </div>
      </div>
    </section>
  );
}
