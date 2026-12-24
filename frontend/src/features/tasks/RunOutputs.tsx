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
  RunManifest,
} from "../../contracts/contracts.ts";
import { FileMenuScope, type MenuFile } from "../../components/FileMenu.tsx";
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
import { OutputFileRow } from "./OutputFileRow.tsx";
import {
  EarlierMedia,
  VersionRow,
  type OutputItemProps,
  type OutputPreview,
} from "./OutputVersions.tsx";
import {
  menuFile,
  outputRows,
  type EarlierOutputs,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
  type OutputVersionsLoader,
} from "./reply-files.ts";
import { ReplyImage } from "./ReplyImage.tsx";
import { ReplyVideo } from "./ReplyVideo.tsx";
import {
  useOutputVersions,
  useRunLabels,
  type RunLabels,
} from "./useOutputVersions.ts";

type Output = ConversationOutputView;

const none: ReadonlyMap<string, FileDescription> = new Map();
const noRuns: readonly RunManifest[] = [];
const noneExpanded: Readonly<Record<string, boolean>> = {};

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
  describe,
  loadPreview,
  loadThumbnail,
  loadVersions,
  onPreviewVersion,
  manifest = noRuns,
  filter,
  onFilterChange,
  expanded,
  onExpandedChange,
  searchInHeader = false,
}: {
  /** The Host's list, in its order: every output of the conversation. */
  outputs: readonly ConversationOutputView[];
  taskId: string;
  disabled?: boolean;
  onPreview?: OutputPreview;
  /** Asks the Host what each file holds now before enabling its row. */
  describe?: FileDescriber;
  loadPreview?: FilePreviewLoader;
  /** The Host's reduced image each image row shows. */
  loadThumbnail?: FileThumbnailLoader;
  /** Asks the Host for an output's versions, once they are to be shown. */
  loadVersions?: OutputVersionsLoader;
  onPreviewVersion?: EarlierOutputs["open"];
  /** Every Run of the conversation: which turn a version is of, and when. */
  manifest?: readonly RunManifest[];
  filter?: OutputFilter;
  onFilterChange?: (value: OutputFilter) => void;
  /** Whose versions are shown, by path. */
  expanded?: Readonly<Record<string, boolean>>;
  onExpandedChange?: (displayPath: string, expanded: boolean) => void;
  searchInHeader?: boolean;
}) {
  const { t, locale } = useI18n();
  const [localFilter, setLocalFilter] = useState(allFiles);
  const current = filter ?? localFilter;
  const update = onFilterChange ?? setLocalFilter;
  const [localExpanded, setLocalExpanded] = useState(noneExpanded);
  const expandedOutputs = expanded ?? localExpanded;
  const expand =
    onExpandedChange ??
    ((path: string, open: boolean) =>
      setLocalExpanded((shown) => ({ ...shown, [path]: open })));
  const runs = useRunLabels(manifest);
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
  const count = outputs.reduce(
    (rows, output, index) => rows + (visible[index] ? outputRows(output) : 0),
    0,
  );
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
          {outputs.map((output, index) => (
            <OutputItem
              key={output.id}
              output={output}
              taskId={taskId}
              hidden={!visible[index]}
              disabled={disabled}
              description={descriptions.get(output.id)}
              expanded={!!expandedOutputs[output.displayPath]}
              onExpandedChange={(open) => expand(output.displayPath, open)}
              runs={runs}
              loadVersions={disabled ? undefined : loadVersions}
              onPreview={onPreview}
              onPreviewVersion={onPreviewVersion}
              describe={describe}
              loadPreview={loadPreview}
              loadThumbnail={loadThumbnail}
            />
          ))}
        </ul>
      </div>
    </div>
  );
}

/**
 * What opens an output as it is now. An MP4 is playable under its output
 * identity, never by path alone.
 */
function currentOpener({
  output,
  taskId,
  description,
  onPreview,
}: OutputItemProps) {
  const kind = output.kind ?? description?.kind;
  // A file opens a tab once the Host found it; an image or a video shows its
  // own state in place.
  const reachable = kind !== "file" || description !== undefined;
  if (!kind || !reachable || !onPreview) return undefined;
  const target = {
    kind: "output" as const,
    taskId,
    runId: output.runId,
    outputId: output.id,
  };
  return (opener: HTMLButtonElement) =>
    kind === "video"
      ? onPreview(taskId, output.displayPath, opener, target)
      : onPreview(taskId, output.displayPath, opener);
}

/**
 * One output. A file's versions are under its row, for whoever opens them; a
 * picture or a video a later turn left anew is a row of its own beside those
 * before it, told apart by their turns.
 */
function OutputItem(props: OutputItemProps) {
  const { output, taskId, expanded, runs, loadVersions } = props;
  const { t } = useI18n();
  const listId = useId();
  const count = output.redacted ? 1 : (output.versionCount ?? 1);
  const media = outputRows(output) > 1;
  const versions = useOutputVersions(
    taskId,
    output,
    count > 1 && (media || expanded) ? loadVersions : undefined,
  );
  if (count === 1) return <CurrentOutput {...props} />;
  const answered = Array.isArray(versions) ? versions : null;
  const rows = answered?.length ?? count;
  if (media) {
    const latest = answered?.at(-1);
    return (
      <>
        {Array.from({ length: rows - 1 }, (_, index) => (
          <EarlierMedia
            {...props}
            key={index}
            entry={versions === "failed" ? versions : answered?.[index]}
          />
        ))}
        <CurrentOutput {...props} when={latest ? runs(latest.runId) : ""} />
      </>
    );
  }
  const label = t("outputs.versions", { count });
  return (
    <CurrentOutput
      {...props}
      toggle={
        <button
          type="button"
          className="output-versions-toggle focus-ring"
          aria-label={[fileName(output.displayPath), label].join(
            t("file_card.separator"),
          )}
          aria-expanded={expanded}
          aria-controls={expanded ? listId : undefined}
          disabled={props.disabled}
          onClick={() => props.onExpandedChange(!expanded)}
        >
          {label}
          <Icon name="chevron" />
        </button>
      }
    >
      {expanded && (
        <FileMenuScope
          resetKey={JSON.stringify([taskId, output.id, props.disabled])}
        >
          <ul id={listId} className="output-versions">
            {versions === "failed" ? (
              <li className="output-versions-state" role="status">
                {t("file_card.state.error")}
              </li>
            ) : (
              Array.from({ length: rows }, (_, index) => rows - index).map(
                (number) => (
                  <li key={number}>
                    <VersionRow
                      {...props}
                      number={number}
                      latest={number === rows}
                      onLatest={currentOpener(props)}
                      entry={answered?.[number - 1]}
                    />
                  </li>
                ),
              )
            )}
          </ul>
        </FileMenuScope>
      )}
    </CurrentOutput>
  );
}

/** An output as it is now: the file in the Workspace. */
function CurrentOutput({
  when,
  toggle,
  children,
  ...props
}: OutputItemProps & {
  /** The turn it is of, beside others of the same name. */
  when?: string;
  toggle?: ReactNode;
  children?: ReactNode;
}) {
  const { output, taskId, hidden, disabled, description } = props;
  const { describe, loadPreview, loadThumbnail } = props;
  const kind = output.kind ?? description?.kind;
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
  const open = currentOpener(props);
  return (
    <li
      hidden={hidden}
      className="run-output"
      data-output-id={output.id}
      data-kind={kind ?? "file"}
    >
      <FileMenuScope
        className={
          media ? "run-output-card run-output-card-media" : "run-output-card"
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
          !!props.onPreview,
        ])}
      >
        {media && !hidden && (
          <div className="run-output-media">
            {kind === "image" ? (
              <ReplyImage
                target={target}
                displayPath={output.displayPath}
                // Only a description of older history knows its size in
                // advance.
                size={description?.kind === "image" ? description : undefined}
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
          sourceAvailable={
            description?.kind === "file" && description.previewable
          }
          when={when}
          toggle={toggle}
          onPreview={open}
        />
        {children}
      </FileMenuScope>
    </li>
  );
}

function OutputRow({
  output,
  taskId,
  disabled,
  sourceAvailable,
  when,
  toggle,
  onPreview,
}: {
  output: Output;
  taskId: string;
  disabled: boolean;
  sourceAvailable: boolean;
  /** The turn it is of, beside others of the same name. */
  when?: string;
  toggle?: ReactNode;
  onPreview?: (opener: HTMLButtonElement) => void;
}) {
  const { t, locale } = useI18n();
  const unavailable = disabled || output.redacted;
  const path = output.redacted ? "" : output.displayPath;
  const detail = output.updated
    ? t("outputs.updated")
    : output.sizeBytes === null
      ? undefined
      : t("outputs.delivered_size", {
          bytes: formatInteger(locale, BigInt(output.sizeBytes)),
        });
  const opener = useRef<HTMLButtonElement>(null);
  function viewSource() {
    if (opener.current) onPreview?.(opener.current);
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
                viewSource:
                  output.open === "browser" && sourceAvailable && onPreview
                    ? viewSource
                    : undefined,
              },
            }),
      };
  const shortDetail = output.updated
    ? t("outputs.updated_short")
    : output.sizeBytes === null
      ? undefined
      : formatFileSize(locale, output.sizeBytes);
  return (
    <OutputFileRow
      opener={opener}
      name={path ? fileName(path) : t("outputs.hidden_path")}
      icon={<FileTypeIcon name={fileName(path)} />}
      path={path}
      detail={[when, detail].filter(Boolean).join(" · ")}
      shortDetail={output.redacted ? undefined : (when ?? shortDetail)}
      stacked={when !== undefined}
      file={file}
      onPreview={unavailable ? undefined : onPreview}
      unavailable={unavailable}
    >
      {toggle}
    </OutputFileRow>
  );
}
