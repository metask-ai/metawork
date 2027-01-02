import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type {
  OutputView,
  FileDescriptionResult,
  FileTarget,
} from "../../contracts/contracts.ts";
import { FileMenuScope } from "../../components/FileMenu.tsx";
import { FileTypeIcon } from "../../components/FileTypeIcon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { formatFileSize } from "../../i18n/formatters.ts";
import type { TurnOutput } from "./assistant-output.ts";
import { FileCard, fileName } from "./FileCard.tsx";
import { ReplyAudioGroup, type ReplyAudioItem } from "./ReplyAudio.tsx";
import { ReplyImageGroup, type ReplyImageItem } from "./ReplyImage.tsx";
import { ReplyVideoGroup, type ReplyVideoItem } from "./ReplyVideo.tsx";
import {
  descriptionFailure,
  menuFile,
  type FileDescriber,
  type FilePreviewLoader,
  type FileThumbnailLoader,
} from "./reply-files.ts";

/** Each output's answer, and what it was asked for: its path and content. */
type Descriptions = ReadonlyMap<
  string,
  { asked: string; result: FileDescriptionResult }
>;

/** Whether a reply asks the Host about an output before showing it in full. */
function described(output: OutputView): boolean {
  // A card says what the file holds now. An output from older history has
  // no kind until the Host says what it holds.
  return !output.redacted && (output.kind == null || output.kind === "file");
}

/**
 * Outputs of one reply, by kind alone: images in one strip or as one
 * picture, videos likewise, audio in rows, everything else as cards. An output with a kind
 * takes its place at once; one from older history, which has none, waits as a
 * card until the Host said what it holds, and then joins its kind. Cards fill
 * in what their files hold now once all of them were asked for.
 */
export function RunFiles({
  taskId,
  runId,
  outputs,
  enabled,
  describe,
  load,
  loadThumbnail,
  onOpen,
}: {
  taskId: string;
  runId: string;
  /** Of `runId`, unless one names an earlier turn. */
  outputs: readonly TurnOutput[];
  enabled: boolean;
  describe?: FileDescriber;
  load?: FilePreviewLoader;
  loadThumbnail?: FileThumbnailLoader;
  /** Absent while the Workspace cannot be browsed. */
  onOpen?: (displayPath: string, opener: HTMLButtonElement) => void;
}) {
  const { t } = useI18n();
  const root = useRef<HTMLDivElement>(null);
  const [descriptions, setDescriptions] = useState<Descriptions | null>(null);
  // The answers that still hold: only a file with other content is asked about
  // again, and every one once they were out of view or could not be asked for.
  const held = useRef<Descriptions | null>(null);
  const focused = useRef<string | null>(null);
  const identity = JSON.stringify([
    taskId,
    outputs
      .filter(described)
      .map((output) => [
        output.id,
        output.runId ?? runId,
        output.displayPath,
        output.contentVersion,
      ]),
  ]);
  const targetOf = (output: TurnOutput): FileTarget => ({
    kind: "output",
    taskId,
    runId: output.runId ?? runId,
    outputId: output.id,
  });

  useEffect(() => {
    const element = root.current;
    if (!enabled || !describe || !element) {
      held.current = null;
      return;
    }
    const ask = describe;
    let controller: AbortController | null = null;
    const [task, rows] = JSON.parse(identity) as [string, [string, string][]];
    if (rows.length === 0) return;
    async function describeAll() {
      const current = (controller = new AbortController());
      const next = new Map<
        string,
        { asked: string; result: FileDescriptionResult }
      >();
      for (const row of rows) {
        const [outputId, run] = row;
        const asked = JSON.stringify([task, ...row]);
        const earlier = held.current?.get(outputId);
        if (earlier?.asked === asked && earlier.result.state === "ready") {
          next.set(outputId, earlier);
          continue;
        }
        const result = await ask(
          { kind: "output", taskId: task, runId: run, outputId },
          { signal: current.signal, priority: "prefetch" },
        ).catch((): FileDescriptionResult => ({ state: "error", file: null }));
        if (current.signal.aborted) return;
        next.set(outputId, { asked, result });
      }
      // A card and a button are different elements: what held the focus in
      // the old arrangement holds it in the new one.
      focused.current =
        (root.current?.contains(document.activeElement) &&
          document.activeElement
            ?.closest("[data-output-id]")
            ?.getAttribute("data-output-id")) ||
        null;
      held.current = next;
      setDescriptions(next);
    }
    if (typeof IntersectionObserver === "undefined") {
      void describeAll();
      return () => controller?.abort();
    }
    const observer = new IntersectionObserver(
      (entries) => {
        if (entries.some((entry) => entry.isIntersecting)) {
          if (!controller) void describeAll();
        } else {
          controller?.abort();
          controller = null;
          held.current = null;
        }
      },
      { rootMargin: "240px" },
    );
    observer.observe(element);
    return () => {
      observer.disconnect();
      controller?.abort();
    };
  }, [identity, enabled, describe]);

  useLayoutEffect(() => {
    const id = focused.current;
    focused.current = null;
    if (id === null) return;
    const card = root.current?.querySelector<HTMLElement>(
      `[data-output-id="${CSS.escape(id)}"] .file-card`,
    );
    if (card && !card.contains(document.activeElement))
      card.focus({ preventScroll: true });
  }, [descriptions]);

  const images: ReplyImageItem[] = [];
  const videos: ReplyVideoItem[] = [];
  const audio: ReplyAudioItem[] = [];
  const files: React.ReactNode[] = [];
  for (const output of outputs) {
    if (output.redacted) {
      files.push(
        <li key={output.id} data-output-id={output.id}>
          <FileCard
            name={t("outputs.hidden_path")}
            detail={output.updated ? [t("outputs.updated")] : []}
            menu={null}
          />
        </li>,
      );
      continue;
    }
    const result = descriptions?.get(output.id)?.result;
    const target = targetOf(output);
    const openable = output.open !== undefined;
    const description = result?.state === "ready" ? result.file : null;
    const kind = output.kind ?? description?.kind;
    if (kind === "image") {
      images.push({
        target,
        displayPath: output.displayPath,
        // Only a description of older history knows its size in advance.
        size: description?.kind === "image" ? description : undefined,
        openable,
        contentVersion: output.contentVersion,
      });
      continue;
    }
    if ((kind === "video" || kind === "audio") && load && enabled) {
      (kind === "video" ? videos : audio).push({
        target,
        displayPath: output.displayPath,
        openable,
        contentVersion: output.contentVersion,
      });
      continue;
    }
    if (kind === undefined && !result) {
      files.push(
        <li key={output.id} data-output-id={output.id} aria-busy="true">
          <FileSkeleton name={fileName(output.displayPath)} />
        </li>,
      );
      continue;
    }
    // Busy only while an answer is on its way.
    const asking = described(output) && !result && enabled && !!describe;
    files.push(
      <li
        key={output.id}
        data-output-id={output.id}
        aria-busy={asking ? "true" : undefined}
      >
        <OutputCard
          output={output}
          target={target}
          openable={openable}
          result={result}
          onOpen={enabled ? onOpen : undefined}
        />
      </li>,
    );
  }
  return (
    <div ref={root} className="run-files">
      <ReplyImageGroup
        items={images}
        enabled={enabled}
        load={load}
        loadThumbnail={loadThumbnail}
        describe={describe}
      />
      {load && enabled && (
        <ReplyVideoGroup items={videos} load={load} describe={describe} />
      )}
      {load && enabled && (
        <ReplyAudioGroup items={audio} load={load} describe={describe} />
      )}
      {files.length > 0 && <ul className="run-files-list">{files}</ul>}
    </div>
  );
}

function OutputCard({
  output,
  target,
  openable,
  result,
  onOpen,
}: {
  output: OutputView;
  target: FileTarget;
  openable: boolean;
  /** What the file holds now; absent until the Host answered. */
  result?: FileDescriptionResult;
  onOpen?: (displayPath: string, opener: HTMLButtonElement) => void;
}) {
  const { locale, t } = useI18n();
  const ready = result?.state === "ready";
  return (
    <FileMenuScope resetKey={JSON.stringify(target)}>
      <FileCard
        name={fileName(output.displayPath)}
        detail={[
          ...(result === undefined
            ? []
            : [
                result.state === "ready"
                  ? formatFileSize(locale, result.file.sizeBytes)
                  : t(descriptionFailure(result.state)),
              ]),
          ...(output.updated ? [t("outputs.updated")] : []),
        ]}
        menu={menuFile(target, output.displayPath, {
          openable,
          available: result === undefined || ready,
        })}
        onOpen={
          ready && onOpen
            ? (opener) => onOpen(output.displayPath, opener)
            : undefined
        }
      />
    </FileMenuScope>
  );
}

/** The card a file will probably be, before the Host said what it is. */
function FileSkeleton({ name }: { name: string }) {
  return (
    <div className="file-card" data-pending="true">
      <FileTypeIcon name={name} />
      <span className="file-card-text">
        <span className="file-card-name">{name}</span>
        <span className="file-card-detail" aria-hidden="true">
          {" "}
        </span>
      </span>
    </div>
  );
}
