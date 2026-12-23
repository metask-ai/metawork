import type { FileVersion } from "../contracts/contracts.ts";
import { useI18n } from "../i18n/context.ts";
import { SaveFileButton, type MenuFile } from "./FileMenu.tsx";

/** Which earlier version of a file is shown, and the way to the latest. */
export function VersionNote({
  version,
  copy,
  onLatest,
}: {
  version: FileVersion;
  /** The kept copy to save, where nothing else beside the note offers it. */
  copy?: MenuFile | null;
  /** Absent while the Workspace cannot be browsed. */
  onLatest?: () => void;
}) {
  const { t } = useI18n();
  return (
    <div className="file-version-note">
      <span>{t("outputs.version", { number: version.number })}</span>
      {onLatest && (
        <button type="button" className="focus-ring" onClick={onLatest}>
          {t("outputs.version.latest")}
        </button>
      )}
      {copy && <SaveFileButton file={copy} className="focus-ring" />}
    </div>
  );
}
