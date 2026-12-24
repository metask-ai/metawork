import { useEffect, useLayoutEffect, useRef, useState } from "react";
import type {
  OutputView,
  FileDescriptionResult,
  FileTarget,
} from "../../contracts/contracts.ts";
import { FileMenuScope } from "../../components/FileMenu.tsx";
import { FileTypeIcon } from "../../components/FileTypeIcon.tsx";
import { useI18n } from "../../i18n/context.ts";
import { FileCard, fileName } from "./FileCard.tsx";
import { ReplyAudioGroup, type ReplyAudioItem } from "./ReplyAudio.tsx";
import { ReplyImageGroup, type ReplyImageItem } from "./ReplyImage.tsx";
import { ReplyVideoGroup, type ReplyVideoItem } from "./ReplyVideo.tsx";
import {
  descriptionDetail,
  menuFile,
  runOutputTarget,
  type EarlierOutputs,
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
 * in what their files hold once all of them were asked for: what this Run left
 * in them, when they hold other content by now.
 */
export function RunFiles({
  taskId,
  runId,
  outputs,
  earlier,
  enabled,
  describe,
  load,
  loadThumbnail,
  onOpen,
}: {
  taskId: string;
  runId: string;
  outputs: readonly OutputView[];
  earlier?: EarlierOutputs;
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
    runId,
    outputs
      .filter(described)
      .map((output) => [
        runOutputTarget(taskId, runId, output.id, earlier),
        output.displayPath,
        output.contentVersion,
      ]),
  ]);

  useEffect(() => {
    const element = root.current;
    if (!enabled || !describe || !element) {
      held.current = null;
      return;
    }
    const ask = describe;
    let controller: AbortController | null = null;
    const [, , rows] = JSON.parse(identity) as [
      string,
      string,
      [Extract<FileTarget, { outputId: string }>][],
    ];
    if (rows.length === 0) return;
    async function describeAll() {
      const current = (controller = new AbortController());
      const next = new Map<
        string,
        { asked: string; result: FileDescriptionResult }
      >();
      for (const row of rows) {
        const [target] = row;
        const { outputId } = target;
        const asked = JSON.stringify(row);
        const earlier = held.current?.get(outputId);
        if (earlier?.asked === asked && earlier.result.state === "ready") {
          next.set(outputId, earlier);
          continue;
        }
        const result = await ask(target, {
          signal: current.signal,
          priority: "prefetch",
        }).catch((): FileDescriptionResult => ({ state: "error", file: null }));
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
    const target = runOutputTarget(taskId, runId, output.id, earlier);
    const openable = output.open !== undefined;
    const onLatest =
      target.kind === "outputVersion" && earlier?.openLatest
        ? (opener: HTMLButtonElement | null) =>
            earlier.openLatest?.(output.id, opener)
        : undefined;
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
        onLatest,
      });
      continue;
    }
    if ((kind === "video" || kind === "audio") && load && enabled) {
      (kind === "video" ? videos : audio).push({
        target,
        displayPath: output.displayPath,
        openable,
        contentVersion: output.contentVersion,
        onLatest,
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
          onOpenVersion={enabled ? earlier?.open : undefined}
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
  onOpenVersion,
}: {
  output: OutputView;
  target: FileTarget;
  openable: boolean;
  /** What the target holds; absent until the Host answered. */
  result?: FileDescriptionResult;
  onOpen?: (displayPath: string, opener: HTMLButtonElement) => void;
  onOpenVersion?: EarlierOutputs["open"];
}) {
  const i18n = useI18n();
  const ready = result?.state === "ready";
  function opens() {
    if (target.kind === "outputVersion") {
      // One with no copy opens too: the tab says why, beside the latest.
      const version = result?.version;
      return version && onOpenVersion
        ? (opener: HTMLButtonElement) => onOpenVersion(target, version, opener)
        : undefined;
    }
    // A video plays under its output identity, never in a tab by path.
    return result?.state === "ready" && result.file.kind !== "video" && onOpen
      ? (opener: HTMLButtonElement) => onOpen(output.displayPath, opener)
      : undefined;
  }
  return (
    <FileMenuScope resetKey={JSON.stringify(target)}>
      <FileCard
        name={fileName(output.displayPath)}
        detail={[
          ...descriptionDetail(i18n, result),
          ...(output.updated ? [i18n.t("outputs.updated")] : []),
        ]}
        menu={menuFile(target, output.displayPath, {
          openable,
          available: result === undefined || ready,
        })}
        onOpen={opens()}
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
