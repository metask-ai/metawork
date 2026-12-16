import {
  useEffect,
  useId,
  useLayoutEffect,
  useRef,
  useState,
  type ComponentProps,
  type RefObject,
} from "react";
import type {
  DeliveredOutputView,
  FileDescription,
  FileReferenceView,
  FileTarget,
  TaskView,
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
type GeneratedItem = { runId: string; reference: FileReferenceView };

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

// Keep the latest generated reference for each path outside the delivery list.
export function otherGeneratedMedia(task: TaskView) {
  const delivered = new Set(
    task.conversationOutputs
      ?.filter((o) => !o.redacted)
      .map((o) => o.displayPath),
  );
  const media = new Map<string, GeneratedItem>();
  for (const run of task.runs) {
    for (const reference of run.fileReferences?.media ?? []) {
      const path = reference.displayPath;
      if (
        (reference.generatedImage || reference.generatedVideo) &&
        path &&
        !delivered.has(path)
      )
        media.set(path, { runId: run.id, reference });
    }
  }
  return [...media.values()];
}

function GeneratedMedia({
  taskId,
  items,
  disabled,
  load,
  describe,
  onOpen,
}: {
  taskId: string;
  items: GeneratedItem[];
  disabled: boolean;
  load: FilePreviewLoader;
  describe?: FileDescriber;
  onOpen: (
    taskId: string,
    runId: string,
    reference: FileReferenceView,
    opener: HTMLButtonElement,
  ) => void;
}) {
  const { t } = useI18n();
  function section(title: string, group: GeneratedItem[]) {
    if (!group.length) return null;
    return (
      <section className="panel-generated-media">
        <h3>{title}</h3>
        <ul className="run-outputs-list">
          {group.map(({ runId, reference }) => {
            const target = {
              kind: "reference" as const,
              taskId,
              runId,
              fileReferenceId: reference.id,
            };
            const open = (opener: HTMLButtonElement) =>
              onOpen(taskId, runId, reference, opener);
            const thumbnail = {
              target,
              displayPath: reference.displayPath,
              load,
              describe,
              onOpen: open,
            };
            return (
              <li
                className="run-output run-output-card-media"
                key={JSON.stringify(target)}
                data-kind={reference.generatedVideo ? "video" : "image"}
              >
                <div className="run-output-media">
                  {reference.generatedVideo ? (
                    !disabled && <ReplyVideo thumbnail {...thumbnail} />
                  ) : (
                    <ReplyImage thumbnail enabled={!disabled} {...thumbnail} />
                  )}
                </div>
                <div className="run-output-row">
                  <button
                    type="button"
                    className="run-output-file focus-ring"
                    title={reference.displayPath}
                    aria-label={fileName(reference.displayPath)}
                    disabled={disabled}
                    onClick={(event) => open(event.currentTarget)}
                  >
                    <OutputName name={fileName(reference.displayPath)} />
                  </button>
                </div>
              </li>
            );
          })}
        </ul>
      </section>
    );
  }
  return (
    <>
      {section(
        t("outputs.generated_images"),
        items.filter(({ reference }) => reference.generatedImage),
      )}
      {section(
        t("outputs.generated_videos"),
        items.filter(({ reference }) => reference.generatedVideo),
      )}
    </>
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
  generated = [],
  onOpenGenerated,
  filter,
  onFilterChange,
  searchInHeader = false,
}: {
  outputs: readonly Output[];
  taskId: string;
  disabled?: boolean;
  onPreview?: OutputPreview;
  /** Asks the Host what each file holds now before enabling its row. */
  describe?: FileDescriber;
  loadPreview?: FilePreviewLoader;
  generated?: GeneratedItem[];
  onOpenGenerated?: ComponentProps<typeof GeneratedMedia>["onOpen"];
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
  if (!outputs.length && !generated.length)
    return <p className="task-panel-empty">{t("outputs.empty")}</p>;

  // Search only visible paths. Never infer a type or a match from a hidden path.
  const available = new Set<OutputCategory>();
  const kinds = outputs.map((output) => {
    if (output.redacted) return null;
    const kind = descriptions.get(output.id)?.kind;
    const category =
      kind === "image" || kind === "video"
        ? kind
        : fileCategory(fileName(output.displayPath));
    available.add(category);
    return category;
  });
  const generatedKind = ({ reference }: GeneratedItem) =>
    reference.generatedVideo ? "video" : "image";
  for (const item of generated) available.add(generatedKind(item));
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
  const visibleMedia = generated.filter((item) =>
    matches(item.reference.displayPath, generatedKind(item)),
  );
  const count = visible.filter(Boolean).length;
  const total = count + visibleMedia.length;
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
            <span>{formatInteger(locale, total)}</span>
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
        {!total && (
          <p className="output-no-results" role="status">
            {t("outputs.no_results")}
          </p>
        )}
        <ul ref={root} className="run-outputs-list" hidden={!count}>
          {outputs.map((output, index) => {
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
        {visibleMedia.length > 0 && loadPreview && onOpenGenerated && (
          <GeneratedMedia
            taskId={taskId}
            items={visibleMedia}
            disabled={disabled}
            load={loadPreview}
            describe={describe}
            onOpen={onOpenGenerated}
          />
        )}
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
  const descriptionId = useId();
  const unavailable = disabled || output.redacted;
  const path = output.redacted ? "" : output.displayPath;
  const name = path ? fileName(path) : t("outputs.hidden_path");
  const detail = output.updated
    ? t("outputs.updated")
    : t("outputs.delivered_size", {
        bytes: formatInteger(locale, BigInt(output.sizeBytes)),
      });
  const description = [path, detail].filter(Boolean).join(" · ");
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
  const openMenu = useOpenFileMenu();
  const trigger = useFileMenuTrigger(file);
  const contents = (
    <>
      <FileTypeIcon name={path ? name : ""} />
      <OutputName
        name={name}
        detail={
          output.redacted
            ? undefined
            : output.updated
              ? t("outputs.updated_short")
              : formatFileSize(locale, output.sizeBytes)
        }
      />
    </>
  );
  return (
    <div className="run-output-row">
      {onPreview && !unavailable ? (
        <button
          ref={opener}
          type="button"
          className="run-output-file focus-ring"
          aria-label={name}
          aria-describedby={descriptionId}
          title={description}
          onClick={preview}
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
