import type {
  ConversationOutputView,
  FileDescription,
  FileTarget,
  OutputVersionView,
} from "../../contracts/contracts.ts";
import { FileMenuScope } from "../../components/FileMenu.tsx";
import { FileTypeIcon } from "../../components/FileTypeIcon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { formatFileSize } from "../../i18n/formatters.ts";
import { fileName } from "./FileCard.tsx";
import { OutputFileRow } from "./OutputFileRow.tsx";
import {
  menuFile,
  type EarlierOutputs,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
  type OutputVersionsLoader,
  type OutputVersionTarget,
} from "./reply-files.ts";
import { ReplyImage } from "./ReplyImage.tsx";
import { ReplyVideo } from "./ReplyVideo.tsx";
import type { RunLabels } from "./useOutputVersions.ts";

export type OutputPreview = (
  taskId: string,
  path: string,
  opener: HTMLButtonElement,
  videoTarget?: Extract<FileTarget, { kind: "output" }>,
) => void;

export type OutputItemProps = {
  output: ConversationOutputView;
  taskId: string;
  hidden: boolean;
  disabled: boolean;
  description?: FileDescription;
  expanded: boolean;
  onExpandedChange: (expanded: boolean) => void;
  runs: RunLabels;
  loadVersions?: OutputVersionsLoader;
  onPreview?: OutputPreview;
  onPreviewVersion?: EarlierOutputs["open"];
  describe?: FileDescriber;
  loadPreview?: FilePreviewLoader;
  loadThumbnail?: FileThumbnailLoader;
};

function joined(...parts: (string | undefined)[]): string {
  return parts.filter(Boolean).join(" · ");
}

/** What there is of an earlier version: its copy, or why there is none. */
function useEarlierVersion(
  { output, taskId, disabled, runs, onPreviewVersion }: OutputItemProps,
  entry: OutputVersionView | undefined,
) {
  const { t, locale } = useI18n();
  if (!entry) return null;
  const { version } = entry;
  const kept = !version.unavailable && !disabled;
  const target: OutputVersionTarget = {
    kind: "outputVersion",
    taskId,
    runId: entry.runId,
    outputId: output.id,
  };
  return {
    target,
    when: runs(entry.runId),
    size: entry.sizeBytes ? formatFileSize(locale, entry.sizeBytes) : undefined,
    gap: version.unavailable
      ? t(`outputs.version.${version.unavailable}`)
      : undefined,
    kept,
    file: kept ? menuFile(target, output.displayPath) : null,
    open:
      kept && onPreviewVersion
        ? (opener: HTMLButtonElement) =>
            onPreviewVersion(target, version, opener)
        : undefined,
  };
}

/** A picture or a video of an earlier turn, whose file holds another by now. */
export function EarlierMedia({
  entry,
  ...props
}: OutputItemProps & { entry?: OutputVersionView | "failed" }) {
  const { output, hidden, disabled, loadPreview, loadThumbnail, describe } =
    props;
  const { t } = useI18n();
  const answered = entry === "failed" ? undefined : entry;
  const version = useEarlierVersion(props, answered);
  const name = fileName(output.displayPath);
  const shown = version?.kept &&
    loadPreview && {
      target: version.target,
      displayPath: output.displayPath,
      openable: false,
      load: loadPreview,
      describe,
      thumbnail: true,
      onOpen: version.open,
    };
  return (
    <li
      hidden={hidden}
      className="run-output"
      data-kind={output.kind}
      aria-busy={!entry || undefined}
    >
      <FileMenuScope
        className="run-output-card run-output-card-media"
        resetKey={JSON.stringify([version?.target, disabled])}
      >
        <div className="run-output-media">
          {!shown || hidden ? (
            <FileTypeIcon name={name} />
          ) : output.kind === "image" ? (
            <ReplyImage {...shown} enabled loadThumbnail={loadThumbnail} />
          ) : (
            <ReplyVideo {...shown} />
          )}
        </div>
        <OutputFileRow
          name={name}
          path={output.displayPath}
          detail={
            version
              ? joined(version.when, version.gap ?? version.size)
              : entry && t("file_card.state.error")
          }
          shortDetail={
            version
              ? joined(version.when, version.gap)
              : entry && t("file_card.state.error")
          }
          stacked
          copyLabel={joined(name, version?.when)}
          file={version?.file ?? null}
          onPreview={version?.open}
          unavailable={disabled}
        />
      </FileMenuScope>
    </li>
  );
}

/** One version of a file, under the file's own row. */
export function VersionRow({
  number,
  latest,
  onLatest,
  entry,
  ...props
}: OutputItemProps & {
  number: number;
  latest: boolean;
  /** Opens the file as it is now. */
  onLatest?: (opener: HTMLButtonElement) => void;
  entry?: OutputVersionView;
}) {
  const { output, disabled } = props;
  const { t } = useI18n();
  const version = useEarlierVersion(props, entry);
  const label = t("outputs.version", { number });
  // The latest is the file itself, whether or not a copy of it is kept.
  const detail =
    version &&
    joined(version.when, (latest ? undefined : version.gap) ?? version.size);
  return (
    <OutputFileRow
      name={latest ? joined(label, t("outputs.version.current")) : label}
      path={output.displayPath}
      detail={detail ?? undefined}
      shortDetail={detail ?? undefined}
      stacked
      copyLabel={label}
      file={latest ? null : (version?.file ?? null)}
      onPreview={disabled ? undefined : latest ? onLatest : version?.open}
      unavailable={disabled}
    />
  );
}
