import type { AppSnapshot } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";

/**
 * The General section's one row about the folder shared with MetaCodes: that new
 * Tasks are kept there too and what that means, or why they are not and what makes
 * the next ones shared. The Host says which; until it does there is no row.
 */
export function SharedFolderSetting({
  shared,
  notShared,
}: {
  shared: AppSnapshot["newTasksShared"];
  notShared: AppSnapshot["newTasksNotShared"];
}) {
  const { t } = useI18n();
  if (notShared)
    return (
      <Row
        // Where MetaCodes keeps its own elsewhere, the folder itself is fine.
        title={t(
          notShared.reason === "metacodes_elsewhere" ||
            notShared.reason === "metacodes_fell_back"
            ? "settings.new_tasks_not_shared.title"
            : "settings.shared_folder.unusable",
        )}
        summary={t(`settings.new_tasks_not_shared.${notShared.reason}`)}
        path={notShared.path}
        notes={[t(`settings.new_tasks_not_shared.${notShared.reason}_help`)]}
      />
    );
  if (!shared) return null;
  return (
    <Row
      title={t("settings.shared_folder.title")}
      summary={t("settings.shared_folder.summary")}
      path={shared.path}
      notes={[
        t("settings.shared_folder.keys"),
        t("settings.shared_folder.help"),
      ]}
    />
  );
}

function Row({
  title,
  summary,
  path,
  notes,
}: {
  title: string;
  summary: string;
  path: string | null;
  notes: string[];
}) {
  return (
    <div className="settings-row">
      <div className="settings-automatic-root-copy">
        <span className="settings-row-label">{title}</span>
        <p>{summary}</p>
        {path !== null && (
          <div className="settings-automatic-root-value">
            <code className="settings-automatic-root-location" title={path}>
              {path}
            </code>
          </div>
        )}
        {notes.map((note) => (
          <p key={note}>{note}</p>
        ))}
      </div>
    </div>
  );
}
