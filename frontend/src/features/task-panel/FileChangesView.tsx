import { ChevronsDownUp, ChevronsUpDown } from "lucide-react";
import { memo, useCallback, useLayoutEffect, useRef } from "react";

import type { MenuFile } from "../../components/FileMenu.tsx";
import {
  SelectionMenu,
  type SelectionMenuOption,
} from "../../components/ui/SelectionMenu.tsx";
import { Button } from "../../components/ui/button.tsx";
import { useEventCallback } from "../../components/ui/useEventCallback.ts";
import type { RunManifest } from "../../contracts/contracts.ts";
import { useI18n } from "../../i18n/context.ts";
import { formatDateTime, formatInteger } from "../../i18n/formatters.ts";
import type { ChangedFile } from "../../stores/file-change-groups.ts";
import { FileChangeSection, LineCounts } from "./FileChangeSection.tsx";
import {
  countLines,
  mergeFileChanges,
  type FilePart,
  type RecordedChange,
} from "./file-change-merge.ts";
import type {
  FileChangeDiffState,
  FileChangesControl,
  FileChangesScope,
} from "./useFileChanges.ts";

export type FileChangesReview = Pick<
  FileChangesControl,
  | "scope"
  | "files"
  | "turns"
  | "listState"
  | "known"
  | "stateOf"
  | "focus"
  | "focusHandled"
  | "approach"
  | "shows"
  | "retry"
  | "retryList"
>;

/** What a file's changes come to, once every one of them was read. */
type Presented = {
  records: readonly RecordedChange[];
  parts: readonly FilePart[];
  counts: ReturnType<typeof countLines>;
};

const recordedDiff = (state: Exclude<FileChangeDiffState, "unread">) =>
  state === "failed" ? ({ status: "failed" } as const) : state.diff;

/** Whether asking again may read what could not be read this time. */
const retryable = (diff: RecordedChange["diff"]) =>
  diff?.status === "failed" ||
  (diff?.status === "unavailable" && diff.reason === "capacity");

/**
 * Joins each file's changes when something about them is new. While a file
 * has a change that is not read yet, it shows what it did before, so that a
 * running turn adds to what is on screen and takes nothing away.
 */
function usePresented(
  files: readonly ChangedFile[],
  stateOf: FileChangesReview["stateOf"],
) {
  const cache = useRef(new Map<string, Presented>());
  const next = new Map<string, Presented>();
  let complete = true;
  for (const { key, changes } of files) {
    const before = cache.current.get(key);
    const records: RecordedChange[] = [];
    for (const { runId, change } of changes) {
      const state = stateOf(runId, change);
      if (state === "unread") continue;
      const diff = recordedDiff(state);
      records.push({ change, diff });
      // What may still be read is not counted, and neither is the rest.
      if (retryable(diff)) complete = false;
    }
    if (records.length < changes.length) {
      complete = false;
      if (before) next.set(key, before);
      continue;
    }
    const same =
      before?.records.length === records.length &&
      records.every(({ change, diff }, index) => {
        const old = before.records[index]!;
        return (
          old.change.id === change.id &&
          (old.diff === diff ||
            (old.diff?.status === "failed" && diff?.status === "failed"))
        );
      });
    if (same) next.set(key, before!);
    else {
      const parts = mergeFileChanges(records);
      next.set(key, { records, parts, counts: countLines(parts) });
    }
  }
  cache.current = next;
  return { presented: next, complete };
}

/** Which turn to review: named by what the user said, and when. */
const ScopeMenu = memo(function ScopeMenu({
  scope,
  turns,
  listState,
  manifest,
  onScopeChange,
  onRetry,
}: Pick<FileChangesReview, "scope" | "turns" | "listState"> & {
  manifest: readonly RunManifest[];
  onScopeChange: (scope: FileChangesScope) => void;
  onRetry: () => void;
}) {
  const { t, locale } = useI18n();
  const said = new Map<string, { excerpt: string | null; time: string }>();
  let excerpt: string | null = null;
  for (const run of manifest) {
    // A retry has no message of its own: it reads as the one it retried.
    if (run.excerpt !== "") excerpt = run.excerpt;
    const at = Number(run.submittedAtUnixMs);
    said.set(run.id, {
      excerpt,
      time: at > 0 ? formatDateTime(locale, new Date(at)) : "",
    });
  }
  const count = (files: number) =>
    t(
      files === 1
        ? "file_changes.file_count.one"
        : "file_changes.file_count.other",
      { fileCount: formatInteger(locale, BigInt(files)) },
    );
  const options: SelectionMenuOption[] = [
    { value: "all", label: t("file_changes.scope.all") },
    ...[...turns].reverse().map(({ runId, fileCount }) => {
      const turn = said.get(runId);
      const label =
        turn?.excerpt ??
        (turn ? t("privacy.sensitive_hidden") : t("file_changes.scope.turn"));
      return {
        value: runId,
        label,
        title: label,
        description: [turn?.time, count(fileCount)].filter(Boolean).join(" · "),
        descriptionKind: "text" as const,
      };
    }),
  ];
  if (listState === "failed")
    options.push({
      value: "retry",
      label: t("file_changes.retry"),
      description: t("file_changes.scope.failed"),
      descriptionKind: "text",
    });
  return (
    <SelectionMenu
      value={scope ?? "all"}
      options={options}
      placeholder={t("file_changes.scope.turn")}
      ariaLabel={t("file_changes.scope")}
      title={options.find(({ value }) => value === scope)?.title}
      helper={
        listState === "unread" ? t("file_changes.scope.loading") : undefined
      }
      disabled={false}
      triggerClassName="file-changes-scope"
      contentClassName="file-changes-scope-menu"
      onValueChange={(value) => {
        if (value === "retry") onRetry();
        else onScopeChange(value === "all" ? null : value);
      }}
    />
  );
});

/** The part of a file's view state that says to show every line. */
const restKey = (key: string) => `${key}:rest`;

/** A deletion says enough by its name; everything else opens at once. */
const opensExpanded = (file: ChangedFile) => file.kind !== "deleted";

/**
 * What a turn, or every turn, changed: each file once, as what came of all
 * that was done to it.
 */
export function FileChangesView({
  review,
  manifest,
  filesAvailable,
  menuFile,
  onOpenFile,
  onScopeChange,
  expandedFiles,
  onFilesExpandedChange,
  scrollTop,
  onScrollTopChange,
}: {
  review: FileChangesReview;
  manifest: readonly RunManifest[];
  /** The workspace can be read now, so its files can be opened. */
  filesAvailable: boolean;
  menuFile: (file: ChangedFile) => MenuFile | null;
  onOpenFile: (path: string, opener: HTMLButtonElement) => void;
  onScopeChange: (scope: FileChangesScope) => void;
  expandedFiles: Record<string, boolean>;
  onFilesExpandedChange: (keys: string[], expanded: boolean) => void;
  scrollTop: number;
  onScrollTopChange: (scrollTop: number) => void;
}) {
  const { t, locale } = useI18n();
  const { files, focus, known } = review;
  const { presented, complete } = usePresented(files, review.stateOf);
  const scroller = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  /** The first file in view and where it stands, which stays where it is. */
  const anchor = useRef<{
    key: string;
    top: number;
    scrollTop: number;
  } | null>(null);

  const isExpanded = (file: ChangedFile) =>
    expandedFiles[file.key] ?? opensExpanded(file);
  const anyExpanded = files.some(isExpanded);
  const sections = () => [
    ...(content.current?.querySelectorAll<HTMLElement>("[data-file-key]") ??
      []),
  ];
  const keepAnchor = useCallback(() => {
    if (!scroller.current) return;
    const { scrollTop } = scroller.current;
    const edge = scroller.current.getBoundingClientRect().top;
    for (const section of sections()) {
      const { top, bottom } = section.getBoundingClientRect();
      if (bottom <= edge + 1) continue;
      const key = section.dataset.fileKey!;
      anchor.current = { key, top: top - edge, scrollTop };
      return;
    }
    anchor.current = null;
  }, []);
  /** Puts the file that was first in view back where it was. */
  const restoreAnchor = useCallback(() => {
    const root = scroller.current;
    const kept = anchor.current;
    if (!root || !kept || root.scrollTop === 0) return;
    const section = sections().find(
      ({ dataset }) => dataset.fileKey === kept.key,
    );
    if (!section) return;
    // Scrolling tells of itself a frame later, so it may have happened since.
    // A position at the very end is one the shorter content ran into.
    const end = root.scrollHeight - root.clientHeight;
    const cut = root.scrollTop < kept.scrollTop && root.scrollTop >= end - 1;
    const wanted = kept.top + (cut ? 0 : kept.scrollTop - root.scrollTop);
    const top =
      section.getBoundingClientRect().top - root.getBoundingClientRect().top;
    if (Math.abs(top - wanted) >= 1) root.scrollTop += top - wanted;
    kept.top = wanted;
    kept.scrollTop = root.scrollTop;
  }, []);
  useLayoutEffect(() => {
    if (scroller.current) scroller.current.scrollTop = scrollTop;
    keepAnchor();
    if (!content.current || typeof ResizeObserver === "undefined") return;
    // Lines that were read, and a panel that was resized, move what follows.
    const observer = new ResizeObserver(restoreAnchor);
    observer.observe(content.current);
    return () => observer.disconnect();
  }, [known]);
  useLayoutEffect(restoreAnchor);

  useLayoutEffect(() => {
    if (!focus || !known) return;
    const file = files.find(({ changes }) =>
      changes.some(({ change }) => change.displayPath === focus.displayPath),
    );
    const section = sections().find(
      ({ dataset }) => dataset.fileKey === file?.key,
    );
    review.focusHandled(focus.requestId);
    if (!file || !section || !scroller.current) return;
    if (!isExpanded(file)) onFilesExpandedChange([file.key], true);
    scroller.current.scrollTop +=
      section.getBoundingClientRect().top -
      scroller.current.getBoundingClientRect().top;
    keepAnchor();
    section
      .querySelector<HTMLElement>(".file-change-toggle")
      ?.focus({ preventScroll: true });
  }, [focus, known, files]);

  const toggle = useEventCallback((file: ChangedFile) => {
    // A file folded from its middle ends up with its name in view.
    if (anchor.current?.key === file.key && anchor.current.top < 0)
      anchor.current.top = 0;
    onFilesExpandedChange([file.key], !isExpanded(file));
  });
  const showRest = useEventCallback((file: ChangedFile) =>
    onFilesExpandedChange([restKey(file.key)], true),
  );
  const openFile = useEventCallback(onOpenFile);
  const fileMenu = useEventCallback(menuFile);
  const approach = useEventCallback(review.approach);
  const retry = useEventCallback(review.retry);
  const retryList = useEventCallback(review.retryList);
  const changeScope = useEventCallback(onScopeChange);

  const totals = [...presented.values()].reduce(
    (sum, { counts }) => ({
      additions: sum.additions + (counts?.additions ?? 0),
      deletions: sum.deletions + (counts?.deletions ?? 0),
    }),
    { additions: 0, deletions: 0 },
  );
  const foldAll = t(
    anyExpanded ? "file_changes.collapse_all" : "file_changes.expand_all",
  );
  return (
    <section className="file-changes" aria-label={t("file_changes.review")}>
      <header className="file-changes-toolbar">
        <h3>
          {known
            ? t(
                files.length === 1
                  ? "file_changes.file_count.one"
                  : "file_changes.file_count.other",
                { fileCount: formatInteger(locale, BigInt(files.length)) },
              )
            : null}
        </h3>
        {known && complete && files.length > 0 && <LineCounts {...totals} />}
        <span className="file-changes-toolbar-space" />
        <ScopeMenu
          scope={review.scope}
          turns={review.turns}
          listState={review.listState}
          manifest={manifest}
          onScopeChange={changeScope}
          onRetry={retryList}
        />
        <button
          type="button"
          className="file-changes-action focus-ring"
          aria-label={foldAll}
          title={foldAll}
          disabled={!known || files.length === 0}
          onClick={() =>
            onFilesExpandedChange(
              files.map(({ key }) => key),
              !anyExpanded,
            )
          }
        >
          {anyExpanded ? (
            <ChevronsDownUp aria-hidden="true" />
          ) : (
            <ChevronsUpDown aria-hidden="true" />
          )}
        </button>
      </header>
      <div
        ref={scroller}
        className="file-changes-scroller"
        onScroll={(event) => {
          keepAnchor();
          onScrollTopChange(event.currentTarget.scrollTop);
        }}
      >
        {known && files.length > 0 ? (
          <div ref={content}>
            {files.map((file) => {
              const shown = presented.get(file.key);
              return (
                <FileChangeSection
                  key={file.key}
                  file={file}
                  parts={shown?.parts ?? null}
                  counts={shown?.counts ?? null}
                  shown={review.shows(file.key)}
                  expanded={isExpanded(file)}
                  whole={expandedFiles[restKey(file.key)] ?? false}
                  openable={filesAvailable && !file.kind.endsWith("deleted")}
                  onApproach={approach}
                  onToggle={toggle}
                  onShowRest={showRest}
                  onOpen={openFile}
                  onRetry={retry}
                  menuFile={fileMenu}
                />
              );
            })}
          </div>
        ) : (
          <div className="file-changes-note" role="status">
            {known ? (
              t("file_changes.empty")
            ) : review.listState === "failed" ? (
              <>
                <p>{t("file_changes.scope.failed")}</p>
                <Button
                  type="button"
                  variant="secondary"
                  size="sm"
                  onClick={review.retryList}
                >
                  {t("file_changes.retry")}
                </Button>
              </>
            ) : (
              t("file_changes.loading")
            )}
          </div>
        )}
      </div>
    </section>
  );
}
