import type { TextRange } from "./diff-lines.ts";
import { hunkSide } from "./diff-lines.ts";
import {
  countSourceLines,
  isWithinHighlightBudget,
  validateHighlightTree,
  type HighlightNode,
} from "./HighlightedSource.tsx";
import type { DiffHunk } from "./recorded-diff.ts";

/** A stretch of a line, and what a grammar calls it where that has a color. */
export type LineSegment = {
  text: string;
  className: string | null;
  marked: boolean;
};

/** The colors of a hunk's lines, by side and by line within it. */
export type HighlightedHunk = Record<"before" | "after", LineSegment[][]>;

type Highlight = (content: string, language: string) => unknown;

/**
 * What reads better in a color of its own. The rest, names and punctuation,
 * is most of a program: it stays text, and the page a third of its size.
 */
const colored = new Set(
  (
    "comment prolog doctype cdata keyword atrule important rule boolean " +
    "number constant symbol builtin tag selector title string char " +
    "attr-value regex inserted deleted"
  ).split(" "),
);

/** Cuts what a grammar made of a text into the text's lines. */
function treeLines(nodes: readonly HighlightNode[]): LineSegment[][] {
  const lines: LineSegment[][] = [[]];
  const visit = (node: HighlightNode, className: string | null) => {
    if (node.type === "element") {
      const own = node.className.some((name) => colored.has(name))
        ? node.className.join(" ")
        : className;
      for (const child of node.children) visit(child, own);
      return;
    }
    node.value.split("\n").forEach((text, index) => {
      if (index > 0) lines.push([]);
      if (!text) return;
      const line = lines.at(-1)!;
      const last = line.at(-1);
      if (last?.className === className) last.text += text;
      else line.push({ text, className, marked: false });
    });
  };
  for (const node of nodes) visit(node, null);
  return lines;
}

/**
 * Colors for a file's hunks, as many of them as its budget reaches. Each side
 * of a hunk is read as one text, so that what runs over lines is known as
 * what it is. A hunk a grammar cannot read stays without colors.
 */
export function highlightHunks(
  hunks: readonly DiffHunk[],
  language: string,
  highlight: Highlight,
): (HighlightedHunk | null)[] {
  let read = "";
  return hunks.map((hunk) => {
    const colored = (side: "before" | "after"): LineSegment[][] | null => {
      const text = hunkSide(hunk, side);
      if (!text) return [];
      read += `${text}\n`;
      if (!isWithinHighlightBudget(read)) return null;
      try {
        const nodes = validateHighlightTree(highlight(text, language), text);
        const lines = nodes && treeLines(nodes);
        return lines?.length === countSourceLines(text) ? lines : null;
      } catch {
        return null;
      }
    };
    const after = colored("after");
    const before = after && colored("before");
    return before ? { before, after } : null;
  });
}

/** Cuts a line where its marks begin and end. */
export function markSegments(
  segments: readonly LineSegment[],
  marks: readonly TextRange[],
): LineSegment[] {
  if (!marks.length) return [...segments];
  const cut: LineSegment[] = [];
  let at = 0;
  for (const segment of segments) {
    const end = at + segment.text.length;
    let from = at;
    for (const [start, stop] of marks) {
      const first = Math.max(from, start);
      const last = Math.min(end, stop);
      if (first >= last) continue;
      if (first > from)
        cut.push({
          ...segment,
          text: segment.text.slice(from - at, first - at),
        });
      cut.push({
        ...segment,
        text: segment.text.slice(first - at, last - at),
        marked: true,
      });
      from = last;
    }
    if (from < end)
      cut.push({ ...segment, text: segment.text.slice(from - at) });
    at = end;
  }
  return cut;
}
