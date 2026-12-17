import {
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
  type RefObject,
} from "react";
import type {
  ConversationOutputView,
  DeliveredOutputView,
  FileDescription,
  FileTarget,
  GeneratedOutputView,
} from "../../contracts/contracts.ts";
import {
  FileMenuScope,
  useFileMenuTrigger,
  useOpenFileMenu,
  type MenuFile,
} from "../../components/FileMenu.tsx";
import { FileTypeIcon, fileCategory } from "../../components/FileTypeIcon.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { formatFileSize, formatInteger } from "../../i18n/formatters.ts";
import { fileName } from "./FileCard.tsx";
import {
  allFiles,
  OutputFilters,
  type OutputCategory,
  type OutputFilter,
} from "./OutputFilters.tsx";
import {
  menuFile,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
} from "./reply-files.ts";
import { ReplyImage } from "./ReplyImage.tsx";
import { ReplyVideo } from "./ReplyVideo.tsx";

type OutputPreview = (
  taskId: string,
  path: string,
  opener: HTMLButtonElement,
  videoTarget?: Extract<FileTarget, { kind: "output" }>,
) => void;
type Output = DeliveredOutputView & { runId: string };
type OpenGenerated = (
  taskId: string,
  output: GeneratedOutputView,
  opener: HTMLButtonElement,
) => void;

function isGenerated(
  output: ConversationOutputView,
): output is GeneratedOutputView {
  return "generated" in output;
}

const none: ReadonlyMap<string, FileDescription> = new Map();

function OutputName({ name, detail }: { name: string; detail?: string }) {
  const dot = name.lastIndexOf(".");
  return (
    <span className="run-output-copy">
      <span className="run-output-name" dir="auto">
        <span>{dot > 0 ? name.slice(0, dot) : name}</span>
        {dot > 0 && <span>{name.slice(dot)}</span>}
      </span>
      {detail && (
        <span className="run-output-meta" aria-hidden="true">
          {detail}
        </span>
      )}
    </span>
  );
}

// Only reachable files can open a tab. A confirmed file with no renderable
// content still has a file identity and actions in the panel.
function useOutputDescriptions(
  root: RefObject<HTMLUListElement | null>,
  taskId: string,
  outputs: readonly Output[],
  describe: FileDescriber | undefined,
): ReadonlyMap<string, FileDescription> {
  const [answered, setAnswered] = useState<{
    identity: string;
    files: ReadonlyMap<string, FileDescription>;
  } | null>(null);
  const focused = useRef<string | null>(null);
  const identity = JSON.stringify([
    taskId,
    outputs
      .filter((output) => !output.redacted)
      .map((output) => [
        output.runId,
        output.id,
        output.displayPath,
        output.sizeBytes,
        output.updated ?? false,
      ]),
  ]);
  useEffect(() => {
    if (!describe) return;
    const ask = describe;
    const controller = new AbortController();
    const [task, rows] = JSON.parse(identity) as [string, [string, string][]];
    void (async () => {
      const files = new Map<string, FileDescription>();
      for (const [runId, outputId] of rows) {
        const result = await ask(
          { kind: "output", taskId: task, runId, outputId },
          { signal: controller.signal, priority: "prefetch" },
        ).catch(() => null);
        if (controller.signal.aborted) return;
        if (result?.state === "ready") files.set(outputId, result.file);
      }
      // A row that becomes a button is a new element: keep the focus it held.
      focused.current =
        (root.current?.contains(document.activeElement) &&
          document.activeElement
            ?.closest("[data-output-id]")
            ?.getAttribute("data-output-id")) ||
        null;
      setAnswered({ identity, files });
    })();
    return () => controller.abort();
  }, [root, identity, describe]);
  useLayoutEffect(() => {
    const id = focused.current;
    focused.current = null;
    if (id === null) return;
    const row = Array.from(
      root.current?.querySelectorAll<HTMLElement>("[data-output-id]") ?? [],
    )
      .find((item) => item.getAttribute("data-output-id") === id)
      ?.querySelector<HTMLElement>(".run-output-file");
    if (row && !row.contains(document.activeElement))
      row.focus({ preventScroll: true });
  }, [root, answered]);
  return describe && answered?.identity === identity ? answered.files : none;
}

export function RunOutputs({
  outputs,
  taskId,
  disabled = false,
  onPreview,
  describe,
  loadPreview,
  loadThumbnail,
  onOpenGenerated,
  filter,
  onFilterChange,
  searchInHeader = false,
}: {
  /** The Host's list, in its order: delivered and generated outputs. */
  outputs: readonly ConversationOutputView[];
  taskId: string;
  disabled?: boolean;
  onPreview?: OutputPreview;
  /** Asks the Host what each file holds now before enabling its row. */
  describe?: FileDescriber;
  loadPreview?: FilePreviewLoader;
  /** The Host's reduced image each image row shows. */
  loadThumbnail?: FileThumbnailLoader;
  onOpenGenerated?: OpenGenerated;
  filter?: OutputFilter;
  onFilterChange?: (value: OutputFilter) => void;
  searchInHeader?: boolean;
}) {
  const { t, locale } = useI18n();
  const [localFilter, setLocalFilter] = useState(allFiles);
  const current = filter ?? localFilter;
  const update = onFilterChange ?? setLocalFilter;
  const root = useRef<HTMLUListElement>(null);
  const delivered = outputs.filter(
    (output): output is Output => !isGenerated(output),
  );
  const descriptions = useOutputDescriptions(
    root,
    taskId,
    delivered,
    !disabled ? describe : undefined,
  );
  if (!outputs.length)
    return <p className="task-panel-empty">{t("outputs.empty")}</p>;

  // Search only visible paths. Never infer a type or a match from a hidden path.
  // A generated output's kind is the Host's.
  const available = new Set<OutputCategory>();
  const kinds = outputs.map((output) => {
    if (output.redacted) return null;
    if (isGenerated(output)) {
      available.add(output.generated);
      return output.generated;
    }
    const kind = descriptions.get(output.id)?.kind;
    const category =
      kind === "image" || kind === "video"
        ? kind
        : fileCategory(fileName(output.displayPath));
    available.add(category);
    return category;
  });
  const query = current.query.trim().toLowerCase();
  const selected = [...available].find((type) => type === current.category);
  const filtering = !!(query || selected);
  function matches(path: string, kind: OutputCategory | null) {
    if (!kind) return !filtering;
    return (
      (!selected || selected === kind) && path.toLowerCase().includes(query)
    );
  }
  const visible = outputs.map((output, index) =>
    matches(output.displayPath, kinds[index]),
  );
  const count = visible.filter(Boolean).length;
  return (
    <div className="task-panel-review output-browser">
      <div className="output-browser-body">
        <OutputFilters
          searchInHeader={searchInHeader}
          value={current}
          onChange={update}
          available={available}
        />
        <div className="output-section-title output-list-title">
          <h3 aria-live="polite">
            {query
              ? t("outputs.results")
              : selected
                ? t(`outputs.category.${selected}`)
                : t("outputs.all_files")}
            <span>{formatInteger(locale, count)}</span>
          </h3>
          {filtering && (
            <button
              type="button"
              className="output-reset focus-ring"
              onClick={() => update(allFiles)}
            >
              {t("outputs.reset_filters")}
            </button>
          )}
        </div>
        {!count && (
          <p className="output-no-results" role="status">
            {t("outputs.no_results")}
          </p>
        )}
        <ul ref={root} className="run-outputs-list" hidden={!count}>
          {outputs.map((output, index) => {
            if (isGenerated(output))
              return (
                <GeneratedItem
                  key={`${output.runId}/${output.fileReferenceId}`}
                  output={output}
                  taskId={taskId}
                  disabled={disabled}
                  visible={visible[index]}
                  load={loadPreview}
                  loadThumbnail={loadThumbnail}
                  describe={describe}
                  onOpen={onOpenGenerated}
                />
              );
            const description = descriptions.get(output.id);
            const media =
              !disabled &&
              !output.redacted &&
              loadPreview &&
              (description?.kind === "image" || description?.kind === "video");
            const target = {
              kind: "output" as const,
              taskId,
              runId: output.runId,
              outputId: output.id,
            };
            // An MP4 is playable under its delivery identity, never by path alone.
            const open =
              description && onPreview
                ? (opener: HTMLButtonElement) =>
                    description.kind === "video"
                      ? onPreview(taskId, output.displayPath, opener, target)
                      : onPreview(taskId, output.displayPath, opener)
                : undefined;
            return (
              <li
                key={output.id}
                hidden={!visible[index]}
                className="run-output"
                data-output-id={output.id}
                data-kind={description?.kind ?? "file"}
              >
                <FileMenuScope
                  className={
                    media
                      ? "run-output-card run-output-card-media"
                      : "run-output-card"
                  }
                  resetKey={JSON.stringify([
                    taskId,
                    output.runId,
                    output.id,
                    output.displayPath,
                    output.redacted,
                    output.open,
                    output.sizeBytes,
                    disabled,
                    !!onPreview,
                  ])}
                >
                  {media && visible[index] && (
                    <div
                      className="run-output-media"
                      key={JSON.stringify(output)}
                    >
                      {description.kind === "image" ? (
                        <ReplyImage
                          target={target}
                          displayPath={output.displayPath}
                          size={description}
                          openable={!!output.open}
                          enabled
                          load={loadPreview}
                          loadThumbnail={loadThumbnail}
                          describe={describe}
                          thumbnail
                          onOpen={open}
                        />
                      ) : (
                        <ReplyVideo
                          target={target}
                          displayPath={output.displayPath}
                          openable={!!output.open}
                          load={loadPreview}
                          describe={describe}
                          thumbnail
                          onOpen={open}
                        />
                      )}
                    </div>
                  )}
                  <OutputRow
                    output={output}
                    taskId={taskId}
                    disabled={disabled}
                    sourceAvailable={
                      description?.kind === "file" && description.previewable
                    }
                    onPreview={open}
                  />
                </FileMenuScope>
              </li>
            );
          })}
        </ul>
      </div>
    </div>
  );
}

function OutputRow({
  output,
  taskId,
  disabled,
  sourceAvailable,
  onPreview,
}: {
  output: Output;
  taskId: string;
  disabled: boolean;
  sourceAvailable: boolean;
  onPreview?: (opener: HTMLButtonElement) => void;
}) {
  const { t, locale } = useI18n();
  const opener = useRef<HTMLButtonElement>(null);
  const unavailable = disabled || output.redacted;
  const path = output.redacted ? "" : output.displayPath;
  const detail = output.updated
    ? t("outputs.updated")
    : t("outputs.delivered_size", {
        bytes: formatInteger(locale, BigInt(output.sizeBytes)),
      });
  function preview() {
    if (opener.current && !unavailable) onPreview?.(opener.current);
  }
  const file: MenuFile | null = unavailable
    ? null
    : {
        ...menuFile(
          { kind: "output", taskId, runId: output.runId, outputId: output.id },
          path,
          { openable: !!output.open },
        ),
        delivery: {
          opensInBrowser: output.open === "browser",
          viewSource:
            output.open === "browser" && sourceAvailable && onPreview
              ? preview
              : undefined,
        },
      };
  return (
    <FileRow
      opener={opener}
      path={path}
      detail={detail}
      shortDetail={
        output.redacted
          ? undefined
          : output.updated
            ? t("outputs.updated_short")
            : formatFileSize(locale, output.sizeBytes)
      }
      file={file}
      onPreview={onPreview && !unavailable ? preview : undefined}
      unavailable={unavailable}
    />
  );
}

/// An image or video the Host generated: its file reference addresses it, and
/// there is no delivery to check it against or size to state.
function GeneratedItem({
  output,
  taskId,
  disabled,
  visible,
  load,
  loadThumbnail,
  describe,
  onOpen,
}: {
  output: GeneratedOutputView;
  taskId: string;
  disabled: boolean;
  visible: boolean;
  load?: FilePreviewLoader;
  loadThumbnail?: FileThumbnailLoader;
  describe?: FileDescriber;
  onOpen?: OpenGenerated;
}) {
  const opener = useRef<HTMLButtonElement>(null);
  const unavailable = disabled || output.redacted;
  const path = output.redacted ? "" : output.displayPath;
  const target = {
    kind: "reference" as const,
    taskId,
    runId: output.runId,
    fileReferenceId: output.fileReferenceId,
  };
  const open =
    onOpen && !unavailable
      ? (button: HTMLButtonElement) => onOpen(taskId, output, button)
      : undefined;
  const thumbnail =
    !unavailable && load && visible
      ? {
          target,
          displayPath: output.displayPath,
          openable: !!output.open,
          load,
          describe,
          thumbnail: true,
          onOpen: open,
        }
      : null;
  return (
    <li
      hidden={!visible}
      className="run-output"
      data-file-reference-id={output.fileReferenceId}
      data-kind={output.generated}
    >
      <FileMenuScope
        className={
          thumbnail
            ? "run-output-card run-output-card-media"
            : "run-output-card"
        }
        resetKey={JSON.stringify([
          taskId,
          output.runId,
          output.fileReferenceId,
          output.displayPath,
          output.redacted,
          output.open,
          disabled,
          !!onOpen,
        ])}
      >
        {thumbnail && (
          <div className="run-output-media" key={JSON.stringify(output)}>
            {output.generated === "video" ? (
              <ReplyVideo {...thumbnail} />
            ) : (
              <ReplyImage
                {...thumbnail}
                loadThumbnail={loadThumbnail}
                enabled
              />
            )}
          </div>
        )}
        <FileRow
          opener={opener}
          path={path}
          file={
            unavailable
              ? null
              : menuFile(target, path, { openable: !!output.open })
          }
          onPreview={
            open
              ? () => {
                  if (opener.current) open(opener.current);
                }
              : undefined
          }
          unavailable={unavailable}
        />
      </FileMenuScope>
    </li>
  );
}

function FileRow({
  opener,
  path,
  detail,
  shortDetail,
  file,
  onPreview,
  unavailable,
}: {
  opener: RefObject<HTMLButtonElement | null>;
  /** Empty when the path is hidden. */
  path: string;
  detail?: string;
  shortDetail?: string;
  file: MenuFile | null;
  onPreview?: () => void;
  unavailable: boolean;
}) {
  const { t } = useI18n();
  const descriptionId = useId();
  const name = path ? fileName(path) : t("outputs.hidden_path");
  const description = [path, detail].filter(Boolean).join(" · ");
  const openMenu = useOpenFileMenu();
  const trigger = useFileMenuTrigger(file);
  const contents: ReactNode = (
    <>
      <FileTypeIcon name={path ? name : ""} />
      <OutputName name={name} detail={shortDetail} />
    </>
  );
  return (
    <div className="run-output-row">
      {onPreview ? (
        <button
          ref={opener}
          type="button"
          className="run-output-file focus-ring"
          aria-label={name}
          aria-describedby={descriptionId}
          title={description}
          onClick={onPreview}
          {...trigger}
        >
          {contents}
        </button>
      ) : (
        <span
          role="group"
          tabIndex={unavailable ? undefined : 0}
          className="run-output-file focus-ring"
          aria-label={name}
          aria-describedby={descriptionId}
          title={description}
          {...trigger}
        >
          {contents}
        </span>
      )}
      <span className="sr-only" id={descriptionId}>
        {description}
      </span>
      {openMenu && file && (
        <button
          type="button"
          className="run-output-more focus-ring"
          aria-label={t("outputs.more")}
          title={t("outputs.more")}
          aria-haspopup="menu"
          onClick={(event) => openMenu(file, event, true)}
          {...trigger}
        >
          <Icon name="more" />
        </button>
      )}
    </div>
  );
}
