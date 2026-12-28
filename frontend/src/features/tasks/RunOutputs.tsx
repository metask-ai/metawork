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
  FileDescription,
  FileTarget,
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
/** Shows the source of a file that a click shows as something else. */
type OutputSource = (
  taskId: string,
  path: string,
  opener: HTMLButtonElement,
) => void;
type Output = ConversationOutputView;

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
// content still has a file identity and actions in the panel. An image or a
// video is what its record says at once; only a file, and an output of older
// history with no kind, wait for the Host.
function describedRow(output: Output): boolean {
  return !output.redacted && (output.kind == null || output.kind === "file");
}

function useOutputDescriptions(
  root: RefObject<HTMLUListElement | null>,
  taskId: string,
  outputs: readonly Output[],
  describe: FileDescriber | undefined,
): ReadonlyMap<string, FileDescription> {
  // What the Host said of each row, by the row and the content it had then.
  const [answered, setAnswered] = useState(none);
  // The answers that still hold: only a row with other content is asked about
  // again, and every row once the Host could not be asked for a while.
  const held = useRef(none);
  const focused = useRef<string | null>(null);
  const rowOf = (output: Output) =>
    JSON.stringify([
      taskId,
      output.runId,
      output.id,
      output.displayPath,
      output.contentVersion,
    ]);
  const identity = JSON.stringify(outputs.filter(describedRow).map(rowOf));
  useEffect(() => {
    if (!describe) {
      held.current = none;
      return;
    }
    const ask = describe;
    const controller = new AbortController();
    const rows = JSON.parse(identity) as string[];
    void (async () => {
      const files = new Map<string, FileDescription>();
      for (const row of rows) {
        const file = held.current.get(row);
        if (file) {
          files.set(row, file);
          continue;
        }
        const [task, runId, outputId] = JSON.parse(row) as string[];
        const result = await ask(
          { kind: "output", taskId: task, runId, outputId },
          { signal: controller.signal, priority: "prefetch" },
        ).catch(() => null);
        if (controller.signal.aborted) return;
        if (result?.state === "ready") files.set(row, result.file);
      }
      // A row that becomes a button is a new element: keep the focus it held.
      focused.current =
        (root.current?.contains(document.activeElement) &&
          document.activeElement
            ?.closest("[data-output-id]")
            ?.getAttribute("data-output-id")) ||
        null;
      held.current = files;
      setAnswered(files);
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
  if (!describe) return none;
  return new Map(
    outputs.flatMap((output): [string, FileDescription][] => {
      const file = answered.get(rowOf(output));
      return file ? [[output.id, file]] : [];
    }),
  );
}

export function RunOutputs({
  outputs,
  taskId,
  disabled = false,
  onPreview,
  onViewSource,
  describe,
  loadPreview,
  loadThumbnail,
  filter,
  onFilterChange,
  searchInHeader = false,
}: {
  /** The Host's list, in its order: every output of the conversation. */
  outputs: readonly ConversationOutputView[];
  taskId: string;
  disabled?: boolean;
  onPreview?: OutputPreview;
  onViewSource?: OutputSource;
  /** Asks the Host what each file holds now before enabling its row. */
  describe?: FileDescriber;
  loadPreview?: FilePreviewLoader;
  /** The Host's reduced image each image row shows. */
  loadThumbnail?: FileThumbnailLoader;
  filter?: OutputFilter;
  onFilterChange?: (value: OutputFilter) => void;
  searchInHeader?: boolean;
}) {
  const { t, locale } = useI18n();
  const [localFilter, setLocalFilter] = useState(allFiles);
  const current = filter ?? localFilter;
  const update = onFilterChange ?? setLocalFilter;
  const root = useRef<HTMLUListElement>(null);
  const descriptions = useOutputDescriptions(
    root,
    taskId,
    outputs,
    !disabled ? describe : undefined,
  );
  if (!outputs.length)
    return <p className="task-panel-empty">{t("outputs.empty")}</p>;

  // Search only visible paths. Never infer a type or a match from a hidden path.
  // An output is the kind its record says; only older history asks the Host.
  const available = new Set<OutputCategory>();
  const kinds = outputs.map((output) => {
    if (output.redacted) return null;
    const kind = output.kind ?? descriptions.get(output.id)?.kind;
    const category =
      kind === "image" || kind === "video" || kind === "audio"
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
            const description = descriptions.get(output.id);
            const kind = output.kind ?? description?.kind;
            // A file opens a tab once the Host found it; an image or a video
            // shows its own state in place.
            const reachable = kind !== "file" || description !== undefined;
            const media =
              !disabled &&
              !output.redacted &&
              loadPreview &&
              (kind === "image" || kind === "video");
            const target = {
              kind: "output" as const,
              taskId,
              runId: output.runId,
              outputId: output.id,
            };
            // An MP4 is playable under its output identity, never by path alone.
            const open =
              kind && reachable && onPreview
                ? (opener: HTMLButtonElement) =>
                    kind === "video"
                      ? onPreview(taskId, output.displayPath, opener, target)
                      : onPreview(taskId, output.displayPath, opener)
                : undefined;
            return (
              <li
                key={output.id}
                hidden={!visible[index]}
                className="run-output"
                data-output-id={output.id}
                data-kind={kind ?? "file"}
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
                    output.contentVersion,
                    disabled,
                    !!onPreview,
                  ])}
                >
                  {media && visible[index] && (
                    <div className="run-output-media">
                      {kind === "image" ? (
                        <ReplyImage
                          target={target}
                          displayPath={output.displayPath}
                          // Only a description of older history knows its
                          // size in advance.
                          size={
                            description?.kind === "image"
                              ? description
                              : undefined
                          }
                          openable={!!output.open}
                          contentVersion={output.contentVersion}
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
                          contentVersion={output.contentVersion}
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
                    onPreview={open}
                    onViewSource={
                      onViewSource &&
                      description?.kind === "file" &&
                      description.previewable
                        ? (opener) =>
                            onViewSource(taskId, output.displayPath, opener)
                        : undefined
                    }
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
  onPreview,
  onViewSource,
}: {
  output: Output;
  taskId: string;
  disabled: boolean;
  onPreview?: (opener: HTMLButtonElement) => void;
  onViewSource?: (opener: HTMLButtonElement) => void;
}) {
  const { t, locale } = useI18n();
  const opener = useRef<HTMLButtonElement>(null);
  const unavailable = disabled || output.redacted;
  const path = output.redacted ? "" : output.displayPath;
  const detail = output.updated
    ? t("outputs.updated")
    : output.sizeBytes === null
      ? undefined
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
        // Only bytes recorded when it was shown can be checked against.
        ...(output.sizeBytes === null
          ? {}
          : {
              delivery: {
                opensInBrowser: output.open === "browser",
              },
              viewHtml:
                output.open === "browser" && onViewSource
                  ? {
                      mode: "source",
                      open: () => {
                        if (opener.current) onViewSource(opener.current);
                      },
                    }
                  : undefined,
            }),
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
            : output.sizeBytes === null
              ? undefined
              : formatFileSize(locale, output.sizeBytes)
      }
      file={file}
      onPreview={onPreview && !unavailable ? preview : undefined}
      unavailable={unavailable}
    />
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
