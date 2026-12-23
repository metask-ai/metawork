import type { FileVersion } from "../contracts/contracts.ts";
import { useI18n } from "../i18n/context.ts";

/** Which earlier version of a file is shown, and the way to the latest. */
export function VersionNote({
  version,
  onLatest,
}: {
  version: FileVersion;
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
    </div>
  );
}
