import {
  memo,
  useEffect,
  useMemo,
  useState,
  type CSSProperties,
  type ReactNode,
} from "react";

import { useI18n } from "../../i18n/context.ts";
import {
  highlightHunks,
  markSegments,
  type HighlightedHunk,
  type LineSegment,
} from "./diff-highlight.ts";
import { diffRows, type DiffTextRow } from "./diff-lines.ts";
import type { FilePart } from "./file-change-merge.ts";
import {
  loadDefaultHighlighter,
  resolvePreviewLanguage,
  type LoadHighlighter,
} from "./HighlightedSource.tsx";

type LinesPart = Extract<FilePart, { kind: "diff" | "raw" }>;

const signs = { unchanged: " ", added: "+", removed: "−" } as const;

function Segment({ text, className, marked }: LineSegment): ReactNode {
  if (marked) return <mark className={className ?? undefined}>{text}</mark>;
  return className ? <span className={className}>{text}</span> : text;
}

const Line = memo(function Line({
  row,
  colors,
  plain,
  ending,
}: {
  row: DiffTextRow;
  colors: readonly LineSegment[] | undefined;
  plain: boolean;
  /** What the line's end is called, where it is worth saying. */
  ending: string | null;
}) {
  const kind = plain ? "unchanged" : row.kind;
  const segments = markSegments(
    colors ?? [{ text: row.text, className: null, marked: false }],
    row.marks,
  );
  return (
    <div className="file-change-line" data-kind={kind}>
      <span className="file-change-number">{`${row.line} ${signs[kind]}`}</span>
      <code>
        {segments.map((segment, index) => (
          <Segment key={index} {...segment} />
        ))}
        {/* An empty line keeps its height, and is copied as one. */}
        {row.text === "" && "\n"}
        {ending && <small className="file-change-ending">{ending}</small>}
      </code>
    </div>
  );
});

/** The colors come after the lines: without them everything is there. */
function useHighlightedHunks(
  part: LinesPart,
  displayPath: string,
  load: LoadHighlighter,
): (HighlightedHunk | null)[] | null {
  const [highlighted, setHighlighted] = useState<{
    part: LinesPart;
    hunks: (HighlightedHunk | null)[];
  } | null>(null);
  useEffect(() => {
    if (part.kind !== "diff") return;
    const { hunks } = part;
    // Only the first line can say what a file without an extension is.
    const opening = hunks[0]?.newStart === 1 ? hunks[0].lines : [];
    const first = opening.find(([sign]) => sign !== "-")?.[1] ?? "";
    const language = resolvePreviewLanguage(displayPath, first);
    if (!language) return;
    let timer = 0;
    let current = true;
    load().then(
      ({ highlightSource }) => {
        if (!current) return;
        // Each in a turn of its own: several files can come at once.
        timer = window.setTimeout(() =>
          setHighlighted({
            part,
            hunks: highlightHunks(hunks, language, highlightSource),
          }),
        );
      },
      () => undefined,
    );
    return () => {
      current = false;
      window.clearTimeout(timer);
    };
  }, [part, displayPath, load]);
  return highlighted?.part === part ? highlighted.hunks : null;
}

/** The lines of one part of a file's changes, `limit` of them at most. */
export function FileChangeLines({
  part,
  displayPath,
  plain,
  limit,
  loadHighlighter = loadDefaultHighlighter,
}: {
  part: LinesPart;
  displayPath: string;
  /** Show the lines as those of a file, not as added ones. */
  plain: boolean;
  limit: number;
  loadHighlighter?: LoadHighlighter;
}) {
  const { t } = useI18n();
  const rows = useMemo(
    () => (part.kind === "diff" ? diffRows(part.hunks) : null),
    [part],
  );
  const colors = useHighlightedHunks(part, displayPath, loadHighlighter);
  if (part.kind === "raw" || !rows)
    return (
      <div className="file-change-lines" data-raw="true">
        {(part.kind === "raw" ? part.lines : [])
          .slice(0, limit)
          .map((line, index) =>
            line.startsWith("@@") ? (
              // It names places, and they do not add up.
              <p className="file-change-gap" key={index} aria-hidden="true">
                ⋯
              </p>
            ) : (
              <div
                className="file-change-line"
                key={index}
                data-kind={
                  line.startsWith("+")
                    ? "added"
                    : line.startsWith("-")
                      ? "removed"
                      : "unchanged"
                }
              >
                <code>{line || "\n"}</code>
              </div>
            ),
          )}
      </div>
    );
  let left = limit;
  const shown = rows.filter((row) =>
    row.kind === "gap" ? left > 0 : left-- > 0,
  );
  const widest = shown.reduce(
    (most, row) => (row.kind === "gap" ? most : Math.max(most, row.line)),
    0,
  );
  return (
    <div
      className="file-change-lines"
      style={{ "--line-digits": String(widest).length } as CSSProperties}
    >
      {shown.map((row, index) =>
        row.kind === "gap" ? (
          <p className="file-change-gap" key={index}>
            {t(
              row.count === 1
                ? "file_changes.diff.unchanged_lines.one"
                : "file_changes.diff.unchanged_lines.other",
              { count: row.count },
            )}
          </p>
        ) : (
          <Line
            key={index}
            row={row}
            colors={
              colors?.[row.source.hunk]?.[row.source.side][row.source.index]
            }
            plain={plain}
            ending={
              row.ending === "none"
                ? t("file_changes.diff.no_newline")
                : (row.ending?.toUpperCase() ?? null)
            }
          />
        ),
      )}
    </div>
  );
}
