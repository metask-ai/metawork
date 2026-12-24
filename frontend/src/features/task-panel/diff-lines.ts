import { noNewline, type DiffHunk } from "./recorded-diff.ts";

export type TextRange = readonly [start: number, end: number];

/** A line as it is shown: one number, what became of it and its words. */
export type DiffTextRow = {
  kind: "unchanged" | "added" | "removed";
  /** Where the line stands: in the file before when it was removed. */
  line: number;
  text: string;
  /** The words that differ from the line this one replaces or is replaced by. */
  marks: readonly TextRange[];
  /** How the line ends, where that is all that changed or a break is missing. */
  ending: "crlf" | "lf" | "none" | null;
  /** The line's place in its side of its hunk, to find its colors by. */
  source: { hunk: number; side: "before" | "after"; index: number };
};

export type DiffRow = { kind: "gap"; count: number } | DiffTextRow;

const maxMarkedLine = 500;
const maxMarkedWords = 200;
/** Lines on either side that are looked at for the one a line replaces. */
const pairingReach = 6;
const maxPairedLines = 200;
/** Cells of the word comparisons of one file: a few milliseconds. */
const maxWordCells = 2_000_000;
/** Lines that share less than this are different lines, not changed ones. */
const leastShared = 0.5;

const word =
  /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}]|(?:(?![\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}])[\p{L}\p{N}_])+|\s+|[^\p{L}\p{N}_\s]/gu;

const solidLength = (text: string) => text.replace(/\s/g, "").length;

/** Joins ranges a character or two apart: single letters read worse. */
function joinRanges(ranges: readonly TextRange[]): TextRange[] {
  const joined: TextRange[] = [];
  for (const [start, end] of ranges) {
    const last = joined.at(-1);
    if (last && start - last[1] <= 2)
      joined[joined.length - 1] = [last[0], end];
    else joined.push([start, end]);
  }
  return joined;
}

type WordChange = {
  shared: number;
  removed: TextRange[];
  added: TextRange[];
};

/** Which words of one line became which of another, or null for too many. */
function compareWords(
  before: string,
  after: string,
  cells: { left: number },
): WordChange | null {
  if (before.length > maxMarkedLine || after.length > maxMarkedLine)
    return null;
  const olds = before.match(word) ?? [];
  const news = after.match(word) ?? [];
  const width = news.length + 1;
  const size = (olds.length + 1) * width;
  if (
    olds.length > maxMarkedWords ||
    news.length > maxMarkedWords ||
    size > cells.left
  )
    return null;
  cells.left -= size;
  // Shared characters rather than words: a long name counts for more.
  const table = new Uint16Array(size);
  for (let row = olds.length - 1; row >= 0; row -= 1)
    for (let column = news.length - 1; column >= 0; column -= 1)
      table[row * width + column] =
        olds[row] === news[column]
          ? table[(row + 1) * width + column + 1]! + olds[row]!.length
          : Math.max(
              table[(row + 1) * width + column]!,
              table[row * width + column + 1]!,
            );
  const removed: TextRange[] = [];
  const added: TextRange[] = [];
  let shared = 0;
  let row = 0;
  let column = 0;
  let oldAt = 0;
  let newAt = 0;
  while (row < olds.length || column < news.length) {
    const old = olds[row];
    const next = news[column];
    if (old !== undefined && old === next) {
      shared += solidLength(old);
      oldAt += old.length;
      newAt += old.length;
      row += 1;
      column += 1;
    } else if (
      next === undefined ||
      (old !== undefined &&
        table[(row + 1) * width + column]! >= table[row * width + column + 1]!)
    ) {
      removed.push([oldAt, (oldAt += old!.length)]);
      row += 1;
    } else {
      added.push([newAt, (newAt += next.length)]);
      column += 1;
    }
  }
  const total = solidLength(before) + solidLength(after);
  return {
    shared: total ? (2 * shared) / total : 1,
    removed: joinRanges(removed),
    added: joinRanges(added),
  };
}

/** A line's text without its ending, and what that ending is. */
function splitEnding(raw: string): { text: string; ending: "crlf" | "lf" } {
  const text = raw.endsWith(noNewline) ? raw.slice(0, -1) : raw;
  return text.endsWith("\r")
    ? { text: text.slice(0, -1), ending: "crlf" }
    : { text, ending: "lf" };
}

/** Marks what changed inside the lines of one block that belong together. */
function markBlock(
  removed: readonly { row: DiffTextRow; ending: "crlf" | "lf" }[],
  added: readonly { row: DiffTextRow; ending: "crlf" | "lf" }[],
  cells: { left: number },
) {
  if (removed.length > maxPairedLines || added.length > maxPairedLines) return;
  let from = 0;
  for (const old of removed) {
    let best: { index: number; change: WordChange } | null = null;
    for (
      let index = from;
      index < Math.min(added.length, from + pairingReach);
      index += 1
    ) {
      const change = compareWords(old.row.text, added[index]!.row.text, cells);
      if (
        change &&
        change.shared >= leastShared &&
        change.shared > (best?.change.shared ?? 0)
      )
        best = { index, change };
      if (change?.shared === 1) break;
    }
    if (!best) continue;
    const next = added[best.index]!;
    from = best.index + 1;
    old.row.marks = best.change.removed;
    next.row.marks = best.change.added;
    if (old.row.text === next.row.text && old.ending !== next.ending) {
      old.row.ending = old.ending;
      next.row.ending = next.ending;
    }
  }
}

/** The rows a file's hunks are shown as. */
export function diffRows(hunks: readonly DiffHunk[]): DiffRow[] {
  const rows: DiffRow[] = [];
  const cells = { left: maxWordCells };
  let oldEnd = 1;
  let newEnd = 1;
  hunks.forEach(({ oldStart, newStart, lines }, hunk) => {
    const gap = newStart - newEnd;
    if (gap > 0 && gap === oldStart - oldEnd)
      rows.push({ kind: "gap", count: gap });
    let oldLine = oldStart;
    let newLine = newStart;
    let removed: { row: DiffTextRow; ending: "crlf" | "lf" }[] = [];
    let added: typeof removed = [];
    const closeBlock = () => {
      if (removed.length && added.length) markBlock(removed, added, cells);
      removed = [];
      added = [];
    };
    for (const [sign, raw] of lines) {
      const { text, ending } = splitEnding(raw);
      const side = sign === "-" ? "before" : "after";
      const row: DiffTextRow = {
        kind: sign === "-" ? "removed" : sign === "+" ? "added" : "unchanged",
        line: sign === "-" ? oldLine : newLine,
        text,
        marks: [],
        ending: sign !== " " && raw.endsWith(noNewline) ? "none" : null,
        source: {
          hunk,
          side,
          index: side === "before" ? oldLine - oldStart : newLine - newStart,
        },
      };
      rows.push(row);
      if (sign !== "+") oldLine += 1;
      if (sign !== "-") newLine += 1;
      if (sign === " ") closeBlock();
      else {
        // A line removed after one was added starts another block.
        if (sign === "-" && added.length) closeBlock();
        (sign === "-" ? removed : added).push({ row, ending });
      }
    }
    closeBlock();
    oldEnd = oldLine;
    newEnd = newLine;
  });
  return rows;
}

/** One side of a hunk as a text, to be read by a grammar in one go. */
export function hunkSide(hunk: DiffHunk, side: "before" | "after"): string {
  const other = side === "before" ? "+" : "-";
  return hunk.lines
    .filter(([sign]) => sign !== other)
    .map(([, raw]) => splitEnding(raw).text)
    .join("\n");
}
