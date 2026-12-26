import { useMemo, type ReactNode } from "react";
import { SavedDataNotice } from "../../components/SavedDataNotice.tsx";
import {
  SelectionMenu,
  type SelectionMenuOption,
} from "../../components/ui/SelectionMenu.tsx";
import { useI18n, type Locale } from "../../i18n/context.ts";

/**
 * The Settings page's General section, under its heading. The display
 * language is the app's own (app/provider.tsx installs the locale); the
 * other rows are the features'.
 */
export function GeneralSettings({
  readFailed,
  legacyImport,
  automaticWorkspaceRoot,
  newTasksNotShared,
  privacy,
}: {
  /** The saved settings could not be read, so no change of theirs lasts. */
  readFailed: boolean;
  /** Transition T4: the row offering to import old credentials, if any. */
  legacyImport?: ReactNode;
  /** The workspaces feature's row for the automatic workspace root. */
  automaticWorkspaceRoot: ReactNode;
  /** The Tasks' row that says new ones are not shared, if they are not. */
  newTasksNotShared?: ReactNode;
  /** The feedback feature's automatic error reports, if offered. */
  privacy?: ReactNode;
}) {
  const { locale, setLocale, t } = useI18n();
  const languageOptions = useMemo<SelectionMenuOption[]>(
    () => [
      { value: "en-US", label: t("app.language.en-US") },
      { value: "zh-CN", label: t("app.language.zh-CN") },
      ...(import.meta.env.DEV
        ? [{ value: "pseudo", label: t("app.language.pseudo") }]
        : []),
    ],
    [t],
  );
  return (
    <>
      {readFailed && <SavedDataNotice message={t("settings.read_failed")} />}
      <div className="settings-group">
        <h3 className="settings-group-label">{t("settings.general_basics")}</h3>
        <div className="settings-preference-list">
          <div className="settings-row">
            <div>
              <label htmlFor="settings-language">{t("app.language")}</label>
              <p>{t("settings.language_help")}</p>
            </div>
            <SelectionMenu
              triggerId="settings-language"
              value={locale}
              options={languageOptions}
              placeholder={t("app.language")}
              ariaLabel={t("app.language")}
              disabled={false}
              triggerClassName="settings-control settings-control-compact"
              onValueChange={(value) => setLocale(value as Locale)}
            />
          </div>
          {legacyImport}
          {automaticWorkspaceRoot}
          {newTasksNotShared}
        </div>
      </div>
      {privacy}
    </>
  );
}
