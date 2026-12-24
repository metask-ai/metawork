import type { FileChangeView } from "../../contracts/contracts.ts";
import { Icon } from "../../components/ui/Icon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useI18n } from "../../i18n/context.ts";
import { formatInteger } from "../../i18n/formatters.ts";
import {
  changedFiles,
  orderedFileChanges,
} from "../../stores/file-change-groups.ts";

export function RunFileChangesSummary({
  changes,
  onReview,
}: {
  changes: FileChangeView[];
  onReview: (opener: HTMLButtonElement) => void;
}) {
  const { locale, t } = useI18n();
  // As the review counts them: a file that moved is still one file.
  const uniqueFiles = changedFiles(
    orderedFileChanges(changes).map((change) => ({ runId: "", change })),
  ).length;
  const fileCount = formatInteger(locale, BigInt(uniqueFiles));
  const fileCountMessage = t(
    uniqueFiles === 1
      ? "file_changes.file_count.one"
      : "file_changes.file_count.other",
    { fileCount },
  );
  return (
    <Button
      type="button"
      variant="ghost"
      size="lg"
      className="run-file-changes-summary justify-start gap-2 text-left"
      onClick={(event) => onReview(event.currentTarget)}
    >
      <span className="text-sm text-(--ui-content-muted)" aria-hidden="true">
        <Icon name="file-diff" />
      </span>
      <span className="min-w-0 flex items-center gap-1.5">
        <span className="font-normal text-(--ui-content-muted)">
          {t("file_changes.title")}
        </span>
        <span className="text-(--ui-content-muted)" aria-hidden="true">
          ·
        </span>
        <span className="shrink-0 font-normal text-(--ui-content-muted)">
          {fileCountMessage}
        </span>
      </span>
      <span className="sr-only">{t("file_changes.review")}</span>
      <span aria-hidden="true">
        <Icon name="chevron-right" />
      </span>
    </Button>
  );
}
