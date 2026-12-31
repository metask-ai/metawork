import { memo, useEffect, useMemo, useRef } from "react";

import { FileTypeIcon } from "../../components/FileTypeIcon.tsx";
import { useOpenFileMenu, type MenuFile } from "../../components/FileMenu.tsx";
import { Icon } from "../../components/ui/Icon.tsx";
import { Button } from "../../components/ui/button.tsx";
import { contextMenuProps } from "../../components/ui/context-menu-anchor.ts";
import { useI18n, type MessageId } from "../../i18n/context.ts";
import type { ChangedFile } from "../../stores/file-change-groups.ts";
import { FileChangeLines } from "./FileChangeLines.tsx";
import type { countLines, FilePart } from "./file-change-merge.ts";

/** Lines a new file shows before the rest is asked for, and any file does. */
const newFileLines = 20;
const maxLines = 2_000;
/** How far from the visible part a file is read and shown. */
const nearMargin = "600px 0px";
const lineHeight = 21;

/** Files that hold no lines of text, by name: the Host says nothing of it. */
const noLines =
  /\.(?:png|jpe?g|gif|webp|bmp|tiff?|heic|heif|avif|ico|icns|mp4|m4v|mov|webm|mkv|avi|mpe?g|wmv|mp3|wav|m4a|aac|flac|ogg|oga|opus|pdf|docx?|xlsx?|pptx?|od[tsp]|zip|7z|rar|tar|t?gz|bz2|xz|exe|dll|so|dylib|woff2?|ttf|otf|sqlite3?|db)$/i;

export function LineCounts({
  additions,
  deletions,
}: {
  additions: number;
  deletions: number;
}) {
  const { t } = useI18n();
  if (!additions && !deletions) return null;
  return (
    <span className="file-change-counts">
      <span className="sr-only">
        {t("file_changes.diff.stats", { additions, deletions })}
      </span>
      {additions > 0 && (
        <span aria-hidden="true" data-kind="added">
          +{additions}
        </span>
      )}
      {deletions > 0 && (
        <span aria-hidden="true" data-kind="removed">
          −{deletions}
        </span>
      )}
    </span>
  );
}

const partLines = (part: FilePart): number =>
  part.kind === "diff"
    ? part.hunks.reduce((sum, { lines }) => sum + lines.length, 0)
    : part.kind === "raw"
      ? part.lines.length
      : 0;

/** What a part without lines has to say. */
function partNote(
  part: Extract<FilePart, { kind: "unchanged" | "unavailable" }>,
  file: ChangedFile,
  openable: boolean,
): MessageId {
  if (part.kind === "unchanged")
    switch (file.kind) {
      case "created_and_deleted":
        return "file_changes.note.gone";
      case "created":
        return "file_changes.note.empty";
      case "moved":
        return "file_changes.note.moved";
      default:
        return "file_changes.note.unchanged";
    }
  if (part.reason !== "not_recorded") return `file_changes.note.${part.reason}`;
  if (part.change.kind === "deleted") return "file_changes.note.deleted";
  if (!noLines.test(part.change.displayPath))
    return "file_changes.note.not_recorded";
  return openable
    ? "file_changes.note.no_lines_open"
    : "file_changes.note.no_lines";
}

type FileChangeSectionProps = {
  file: ChangedFile;
  /** What came of the file's changes, once they were read. */
  parts: readonly FilePart[] | null;
  counts: ReturnType<typeof countLines>;
  /** Its lines came near the visible part, and stay. */
  shown: boolean;
  expanded: boolean;
  /** Show every line, also of a long file. */
  whole: boolean;
  openable: boolean;
  onApproach: (key: string, read: boolean) => void;
  onToggle: (file: ChangedFile) => void;
  onShowRest: (file: ChangedFile) => void;
  onOpen: (path: string, opener: HTMLButtonElement) => void;
  onRetry: (file: ChangedFile) => void;
  menuFile: (file: ChangedFile) => MenuFile | null;
};

/** One changed file: its name, what became of it, and its lines. */
export const FileChangeSection = memo(
  function FileChangeSection({
    file,
    parts,
    counts,
    shown,
    expanded,
    whole,
    openable,
    onApproach,
    onToggle,
    onShowRest,
    onOpen,
    onRetry,
    menuFile,
  }: FileChangeSectionProps) {
    const { t } = useI18n();
    const { key, displayPath, fromDisplayPath, kind } = file;
    const section = useRef<HTMLDivElement>(null);
    const openMenu = useOpenFileMenu();
    const read = !!parts;
    // Asked again once the lines are read: with room made for them, fewer
    // files are near than while each was only a name.
    useEffect(() => {
      if (shown) return;
      if (!section.current || typeof IntersectionObserver === "undefined") {
        onApproach(key, read);
        return;
      }
      const observer = new IntersectionObserver(
        (entries) => {
          if (entries.some(({ isIntersecting }) => isIntersecting))
            onApproach(key, read);
        },
        {
          root: section.current.closest(".file-changes-scroller"),
          rootMargin: nearMargin,
        },
      );
      observer.observe(section.current);
      return () => observer.disconnect();
    }, [key, shown, read, onApproach]);

    const slash = displayPath.lastIndexOf("/");
    const name = displayPath.slice(slash + 1);
    const lineCounts = useMemo(() => (parts ?? []).map(partLines), [parts]);
    const lineCount = lineCounts.reduce((sum, lines) => sum + lines, 0);
    // A new file is read as a file: nothing in it was anything else before.
    const plain =
      kind === "created" && parts?.length === 1 && !counts?.deletions;
    const limit = whole ? Infinity : plain ? newFileLines : maxLines;
    const bodyId = `file-change-${key}`;
    // The lines say that a file was modified or moved; the name line does
    // where there are none, and always for a new or a deleted one.
    const kindShown =
      kind === "created" ||
      kind.endsWith("deleted") ||
      (!!parts && !counts && parts[0]!.kind !== "unchanged");
    const menu = contextMenuProps(
      openMenu && openable
        ? (event) => {
            const target = menuFile(file);
            if (target) openMenu(target, event);
          }
        : null,
    );
    let left = limit;
    return (
      <div
        ref={section}
        role="group"
        className="file-change"
        data-file-key={key}
        data-kind={kind}
        aria-busy={!parts}
        aria-label={displayPath}
      >
        <header className="file-change-header">
          <button
            type="button"
            className="file-change-toggle focus-ring"
            aria-expanded={expanded}
            aria-controls={bodyId}
            title={displayPath}
            onClick={() => onToggle(file)}
            {...menu}
          >
            <FileTypeIcon name={name} />
            <span className="file-change-path">
              <span className="file-change-name">{name}</span>
              {/* The rest of the path gives way first. */}
              <span className="file-change-place">
                {fromDisplayPath
                  ? t("file_changes.moved_from", { path: fromDisplayPath })
                  : displayPath.slice(0, Math.max(0, slash))}
              </span>
            </span>
            {file.partial && (
              <span
                className="file-change-partial"
                title={t("file_changes.status.partial_warning")}
              >
                <Icon name="warning" />
                <span className="sr-only">
                  {t("file_changes.status.partial_warning")}
                </span>
              </span>
            )}
            <span className={kindShown ? "file-change-kind" : "sr-only"}>
              {t(`file_changes.kind.${kind}`)}
            </span>
            {counts && !plain && <LineCounts {...counts} />}
            <span className="file-change-chevron" aria-hidden="true">
              <Icon name="chevron" />
            </span>
          </button>
          {!kind.endsWith("deleted") && (
            <button
              type="button"
              className="file-change-open focus-ring"
              aria-label={t("file_changes.open_file", { path: displayPath })}
              title={t("file_changes.open")}
              disabled={!openable}
              onClick={(event) => onOpen(displayPath, event.currentTarget)}
            >
              <Icon name="external-link" />
            </button>
          )}
        </header>
        <div id={bodyId} className="file-change-body" hidden={!expanded}>
          {!expanded ? null : !parts ? (
            <p className="file-changes-note">{t("file_changes.loading")}</p>
          ) : !shown ? (
            // About as high as its lines, so that scrolling stays steady.
            <div
              style={{
                height: Math.min(lineCount + parts.length, limit) * lineHeight,
              }}
              aria-hidden="true"
            />
          ) : (
            <>
              {parts.map((part, index) => {
                const room = Math.max(0, left);
                left -= lineCounts[index]!;
                if (room === 0) return null;
                return (
                  <div key={index}>
                    {part.after && (
                      <p className="file-change-between">
                        {t(`file_changes.after.${part.after}`)}
                      </p>
                    )}
                    {part.incomplete && (
                      <p className="file-changes-note">
                        {t("file_changes.note.incomplete")}
                      </p>
                    )}
                    {part.redacted && (
                      <p className="file-changes-note">
                        {t("file_changes.note.redacted")}
                      </p>
                    )}
                    {part.kind === "diff" || part.kind === "raw" ? (
                      <FileChangeLines
                        part={part}
                        displayPath={displayPath}
                        plain={plain}
                        limit={room}
                      />
                    ) : (
                      <div className="file-changes-note">
                        <p>{t(partNote(part, file, openable))}</p>
                        {part.kind === "unavailable" &&
                          (part.reason === "failed" ||
                            part.reason === "capacity") && (
                            <Button
                              type="button"
                              variant="secondary"
                              size="sm"
                              onClick={() => onRetry(file)}
                            >
                              {t("file_changes.retry")}
                            </Button>
                          )}
                      </div>
                    )}
                  </div>
                );
              })}
              {lineCount > limit && (
                <button
                  type="button"
                  className="file-change-rest focus-ring"
                  onClick={() => onShowRest(file)}
                >
                  {t(
                    lineCount - limit === 1
                      ? "file_changes.show_rest.one"
                      : "file_changes.show_rest.other",
                    { count: lineCount - limit },
                  )}
                </button>
              )}
            </>
          )}
        </div>
      </div>
    );
  },
  (before, after) =>
    // A new snapshot brings new objects for a file nothing happened to.
    sameFile(before.file, after.file) &&
    (
      ["parts", "counts", "shown", "expanded", "whole", "openable"] as const
    ).every((name) => before[name] === after[name]),
);

function sameFile(before: ChangedFile, after: ChangedFile): boolean {
  return (
    before === after ||
    (before.key === after.key &&
      before.displayPath === after.displayPath &&
      before.fromDisplayPath === after.fromDisplayPath &&
      before.kind === after.kind &&
      before.partial === after.partial &&
      before.changes.length === after.changes.length &&
      // Whether the last change can be an output is asked when a menu opens.
      before.changes.at(-1)!.change.outputRegistrationAdmitted ===
        after.changes.at(-1)!.change.outputRegistrationAdmitted)
  );
}
