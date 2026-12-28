import { Button } from "../../components/ui/button.tsx";
import { useOpenFileMenu, type MenuFile } from "../../components/FileMenu.tsx";
import { FileTypeIcon } from "../../components/FileTypeIcon.tsx";
import { useI18n, type MessageId } from "../../i18n/context.ts";

/** Stands for a file whose content is not shown: why, and what else to do. */
export function UnshownFile({
  file,
  reason,
}: {
  file: MenuFile;
  reason: MessageId;
}) {
  const { t } = useI18n();
  const openMenu = useOpenFileMenu();
  return (
    <div className="task-panel-resource-state">
      <div className="task-panel-file-details">
        <FileTypeIcon name={file.displayPath} />
        <strong dir="auto">{file.displayPath.split("/").at(-1)}</strong>
        <p>{t(reason)}</p>
        {openMenu && (
          <Button
            type="button"
            variant="secondary"
            size="sm"
            aria-haspopup="menu"
            onClick={(event) => openMenu(file, event, true)}
          >
            {t("outputs.more")}
          </Button>
        )}
      </div>
    </div>
  );
}
