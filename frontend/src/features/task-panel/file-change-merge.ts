import type {
  FileChangeDiffResult,
  FileChangeView,
} from "../../contracts/contracts.ts";
import {
  noNewline,
  parseRecordedDiff,
  type DiffHunk,
  type DiffLine,
} from "./recorded-diff.ts";

/**
 * Joins what was recorded of one file, change after change, into what came of
 * it: the lines that differ between before the first change and after the
 * last. Pure: nothing here reads the file, which may hold something else now.
 */

/**
 * A change and what was read of it: `diff` is null when it recorded none, and
 * says so when it could not be read this time.
 */
export type RecordedChange = {
  change: FileChangeView;
  diff: FileChangeDiffResult | { status: "failed" } | null;
};

type UnavailableReason =
  Extract<FileChangeDiffResult, { status: "unavailable" }>["reason"] | "failed";

/** What a part of a file's changes has to show. */
type FilePartContent =
  /** Lines that changed, with where they stand. */
  | { kind: "diff"; hunks: DiffHunk[] }
  /** Recorded lines whose places do not add up: shown as they are. */
  | { kind: "raw"; lines: string[] }
  /** Every step was undone by a later one. */
  | { kind: "unchanged" }
  /** Nothing to show, and why. */
  | {
      kind: "unavailable";
      reason: UnavailableReason;
      /** The change this is about. */
      change: FileChangeView;
    };

export type FilePart = FilePartContent & {
  /**
   * What lies between this part and the one before it: something else changed
   * the file, or the two only could not be joined.
   */
  after: "other_change" | "next_change" | null;
  incomplete: boolean;
  redacted: boolean;
};

export const maxMergedChanges = 100;
export const maxMergedCodeUnits = 2 * 1024 * 1024;
/** Cells of the comparison tables one file may fill: about 10 ms. */
const maxTableCells = 4_000_000;
const contextLines = 3;

/** A stretch of the file: its lines, or how many nobody has seen. */
type Piece = DiffLine | readonly ["gap", count: number];

const unseenFile: readonly Piece[] = [["gap", Infinity]];

/** The hunks of a change that can be joined to others, else null. */
function joinableHunks({ change, diff }: RecordedChange): DiffHunk[] | null {
  if (change.status !== "applied" || !change.diffComplete || change.redacted)
    return null;
  if (!diff) {
    // A move that kept the content and a new empty file have no lines to
    // record. Any other change without a diff did not record one.
    const nothing =
      change.beforeBytes === change.afterBytes &&
      (change.kind === "moved" || change.kind === "created");
    return nothing ? [] : null;
  }
  if (diff.status !== "ready" || !diff.complete || diff.redacted) return null;
  return parseRecordedDiff(diff.content).hunks;
}

/**
 * The file after one more change: what it removes and adds, laid over what is
 * known so far. Null when the change does not fit, because a line it names is
 * not the one that is there.
 */
function applyChange(
  state: readonly Piece[],
  hunks: readonly DiffHunk[],
): Piece[] | null {
  const next: Piece[] = [];
  let at = 0;
  /** What is left of the unseen lines at `at`, once some were passed. */
  let unseen: number | null = null;
  let line = 1;
  const push = (piece: Piece) => {
    const last = next.at(-1);
    if (piece[0] === "gap" && last?.[0] === "gap")
      next[next.length - 1] = ["gap", last[1] + piece[1]];
    else next.push(piece);
  };
  /** Passes `count` unseen lines of the piece at `at`. */
  const takeUnseen = (left: number, count: number) => {
    unseen = left - count;
    if (unseen === 0) {
      at += 1;
      unseen = null;
    }
  };
  const copyTo = (target: number): boolean => {
    while (line < target) {
      const piece = state[at];
      if (!piece) return false;
      if (piece[0] === "gap") {
        const left: number = unseen ?? piece[1];
        const count = Math.min(left, target - line);
        push(["gap", count]);
        takeUnseen(left, count);
        line += count;
        continue;
      }
      push(piece);
      at += 1;
      if (piece[0] !== "-") line += 1;
    }
    return true;
  };
  for (const hunk of hunks) {
    if (!copyTo(hunk.oldStart)) return null;
    for (const [sign, text] of hunk.lines) {
      if (sign === "+") {
        push(["+", text]);
        continue;
      }
      while (state[at]?.[0] === "-") push(state[at++]!);
      const piece = state[at];
      if (!piece) return null;
      line += 1;
      if (piece[0] === "gap") {
        // The first anyone has seen of this line.
        push([sign, text]);
        takeUnseen(unseen ?? piece[1], 1);
        continue;
      }
      if (piece[1] !== text) return null;
      at += 1;
      if (sign === " ") push(piece);
      // A line an earlier change added is gone without a trace.
      else if (piece[0] === " ") push(["-", text]);
    }
  }
  if (unseen !== null) push(["gap", unseen]);
  for (let index = unseen === null ? at : at + 1; index < state.length; index++)
    push(state[index]!);
  return next;
}

/** The file after it was deleted: null when lines nobody saw would be left. */
function applyDeletion(
  state: readonly Piece[],
  hunks: readonly DiffHunk[] | null,
): Piece[] | null {
  const after = hunks ? applyChange(state, hunks) : state;
  if (!after) return null;
  const gone: Piece[] = [];
  for (const piece of after) {
    if (piece[0] === "gap") {
      // Deleting a file records all of it, so nothing follows what it names.
      if (!hunks || piece[1] !== Infinity) return null;
      continue;
    }
    // With a diff, every line that was there is in it.
    if (hunks && piece[0] !== "-") return null;
    if (piece[0] === "-") gone.push(piece);
    else if (piece[0] === " ") gone.push(["-", piece[1]]);
  }
  return gone;
}

/**
 * The shortest way from one stretch of lines to another, or null when the
 * table it takes is larger than what is left to spend.
 */
function shortestChange(
  olds: readonly string[],
  news: readonly string[],
  cells: { left: number },
): DiffLine[] | null {
  let head = 0;
  while (head < olds.length && head < news.length && olds[head] === news[head])
    head += 1;
  let tail = 0;
  while (
    tail < olds.length - head &&
    tail < news.length - head &&
    olds[olds.length - 1 - tail] === news[news.length - 1 - tail]
  )
    tail += 1;
  const rows = olds.length - head - tail;
  const columns = news.length - head - tail;
  const lines: DiffLine[] = olds
    .slice(0, head)
    .map((text) => [" ", text] as const);
  if (rows > 0 && columns > 0) {
    const size = (rows + 1) * (columns + 1);
    if (size > cells.left) return null;
    cells.left -= size;
    // At most 4,000,000 cells: the shorter side stays under 65,536 lines.
    const table = new Uint16Array(size);
    const width = columns + 1;
    for (let row = rows - 1; row >= 0; row -= 1)
      for (let column = columns - 1; column >= 0; column -= 1)
        table[row * width + column] =
          olds[head + row] === news[head + column]
            ? table[(row + 1) * width + column + 1]! + 1
            : Math.max(
                table[(row + 1) * width + column]!,
                table[row * width + column + 1]!,
              );
    let row = 0;
    let column = 0;
    while (row < rows && column < columns) {
      const text = olds[head + row]!;
      if (text === news[head + column]) {
        lines.push([" ", text]);
        row += 1;
        column += 1;
      } else if (
        table[(row + 1) * width + column]! >= table[row * width + column + 1]!
      ) {
        lines.push(["-", text]);
        row += 1;
      } else {
        lines.push(["+", news[head + column]!]);
        column += 1;
      }
    }
    for (; row < rows; row += 1) lines.push(["-", olds[head + row]!]);
    for (; column < columns; column += 1)
      lines.push(["+", news[head + column]!]);
  } else {
    for (let row = 0; row < rows; row += 1)
      lines.push(["-", olds[head + row]!]);
    for (let column = 0; column < columns; column += 1)
      lines.push(["+", news[head + column]!]);
  }
  for (let index = olds.length - tail; index < olds.length; index += 1)
    lines.push([" ", olds[index]!]);
  return lines;
}

const side = (lines: readonly DiffLine[], sign: "-" | "+") =>
  lines.filter((line) => line[0] === " " || line[0] === sign).map(([, t]) => t);

/** Splits lines wherever an unchanged one stands. */
function changedBlocks(lines: readonly DiffLine[]): DiffLine[][] {
  const blocks: DiffLine[][] = [];
  for (const line of lines) {
    const block = blocks.at(-1);
    if (block && (block[0]![0] === " ") === (line[0] === " ")) block.push(line);
    else blocks.push([line]);
  }
  return blocks;
}

/**
 * A stretch of known lines without the steps that were undone. Too much for
 * one table, it is worked out where it changed only; too much even there, the
 * lines stay as they were recorded, which is right and only longer.
 */
function settleStretch(
  stretch: readonly DiffLine[],
  cells: { left: number },
): DiffLine[] {
  const settled =
    shortestChange(side(stretch, "-"), side(stretch, "+"), cells) ??
    changedBlocks(stretch).flatMap((block) =>
      block[0]![0] === " "
        ? block
        : (shortestChange(side(block, "-"), side(block, "+"), cells) ?? block),
    );
  // What replaces lines comes after them.
  return changedBlocks(settled).flatMap((block) =>
    block[0]![0] === " "
      ? block
      : [
          ...block.filter(([sign]) => sign === "-"),
          ...block.filter(([sign]) => sign === "+"),
        ],
  );
}

/** What changed in the file, with a few of the lines around each change. */
function stateHunks(state: readonly Piece[]): DiffHunk[] {
  const cells = { left: maxTableCells };
  const hunks: DiffHunk[] = [];
  let oldLine = 1;
  let newLine = 1;
  const addStretch = (stretch: DiffLine[]) => {
    const lines = settleStretch(stretch, cells);
    // How many lines away the nearest change is, looked at from both ends.
    const near = lines.map(() => false);
    for (const step of [1, -1]) {
      let away = Infinity;
      for (
        let index = step > 0 ? 0 : lines.length - 1;
        index >= 0 && index < lines.length;
        index += step
      ) {
        away = lines[index]![0] === " " ? away + 1 : 0;
        if (away <= contextLines) near[index] = true;
      }
    }
    let hunk: DiffHunk | null = null;
    lines.forEach((line, index) => {
      if (near[index]) {
        if (!hunk)
          hunks.push(
            (hunk = { oldStart: oldLine, newStart: newLine, lines: [] }),
          );
        hunk.lines.push(line);
      } else hunk = null;
      if (line[0] !== "+") oldLine += 1;
      if (line[0] !== "-") newLine += 1;
    });
  };
  let stretch: DiffLine[] = [];
  for (const piece of state) {
    if (piece[0] !== "gap") {
      stretch.push(piece);
      continue;
    }
    addStretch(stretch);
    stretch = [];
    oldLine += piece[1];
    newLine += piece[1];
  }
  addStretch(stretch);
  return hunks;
}

/** What one change recorded, on its own. */
function ownPart(record: RecordedChange): FilePartContent {
  const { change, diff } = record;
  if (diff?.status !== "ready")
    return {
      kind: "unavailable",
      reason:
        diff?.status === "failed" ? "failed" : (diff?.reason ?? "not_recorded"),
      change,
    };
  const { hunks, lines } = parseRecordedDiff(diff.content);
  if (!hunks) return { kind: "raw", lines };
  return hunks.length ? { kind: "diff", hunks } : { kind: "unchanged" };
}

/** Changes that follow one another, joined. */
type Joined = { state: Piece[]; first: RecordedChange; last: RecordedChange };

function startJoined(
  record: RecordedChange,
  hunks: DiffHunk[] | null,
): Joined | null {
  const { kind } = record.change;
  const state =
    hunks &&
    (kind === "deleted"
      ? applyDeletion(unseenFile, hunks)
      : applyChange(kind === "created" ? [] : unseenFile, hunks));
  return state && { state, first: record, last: record };
}

function joinNext(
  joined: Joined,
  record: RecordedChange,
  hunks: DiffHunk[] | null,
): Joined | null {
  const { change, diff } = record;
  const last = joined.last.change;
  if (last.afterBytes !== change.beforeBytes) return null;
  // Only a file that is gone is created again.
  if ((change.kind === "created") !== (last.kind === "deleted")) return null;
  const state =
    change.kind === "deleted"
      ? // A deletion needs no lines of its own when the whole file is known.
        change.status === "applied" && !change.redacted && (hunks || !diff)
        ? applyDeletion(joined.state, hunks)
        : null
      : hunks && applyChange(joined.state, hunks);
  return state && { ...joined, state, last: record };
}

function joinedPart({ state, first, last }: Joined): FilePartContent {
  // One change is shown as it was recorded.
  if (first === last && first.diff) return ownPart(first);
  const hunks = stateHunks(state);
  return hunks.length ? { kind: "diff", hunks } : { kind: "unchanged" };
}

/**
 * What a file's changes come to, oldest first. One part when they all follow
 * one another; several where one is missing, hidden or does not fit the last.
 */
export function mergeFileChanges(
  records: readonly RecordedChange[],
): FilePart[] {
  const size = records.reduce(
    (sum, { diff }) =>
      sum + (diff?.status === "ready" ? diff.content.length : 0),
    0,
  );
  const joins =
    records.length <= maxMergedChanges && size <= maxMergedCodeUnits;
  const joinable = records.map((record) =>
    joins ? joinableHunks(record) : null,
  );
  const parts: FilePart[] = [];
  let joined = null as Joined | null;
  const add = (content: FilePartContent, from: RecordedChange) => {
    parts.push({
      ...content,
      after: null,
      incomplete:
        from.diff?.status === "ready" &&
        (!from.diff.complete || !from.change.diffComplete),
      redacted: from.diff?.status === "ready" && from.diff.redacted,
    });
  };
  const close = () => {
    if (joined) add(joinedPart(joined), joined.first);
    joined = null;
  };
  /** What the part each change opens has before it. */
  const opened: FilePart["after"][] = [];
  records.forEach((record, index) => {
    const hunks = joinable[index]!;
    const followed = joined && joinNext(joined, record, hunks);
    if (followed) {
      joined = followed;
      return;
    }
    close();
    const last = records[index - 1];
    // The size before an incomplete change may be one nobody could read.
    const sized =
      record.change.diffComplete || record.change.beforeBytes !== "0";
    const apart =
      (sized && last?.change.afterBytes !== record.change.beforeBytes) ||
      (joinable[index - 1] && hunks);
    opened.push(!last ? null : apart ? "other_change" : "next_change");
    joined = startJoined(record, hunks);
    if (!joined) add(ownPart(record), record);
  });
  close();
  return parts.map((part, index) => ({
    ...part,
    after: opened[index] ?? null,
  }));
}

/** How many lines the parts add and remove; null when none shows any. */
export function countLines(
  parts: readonly FilePart[],
): { additions: number; deletions: number } | null {
  let shown = false;
  let additions = 0;
  let deletions = 0;
  for (const part of parts) {
    if (part.kind === "raw") {
      shown = true;
      for (const line of part.lines) {
        if (line.startsWith("+")) additions += 1;
        else if (line.startsWith("-")) deletions += 1;
      }
    }
    if (part.kind !== "diff") continue;
    shown = true;
    for (const { lines } of part.hunks)
      for (const [sign] of lines) {
        if (sign === "+") additions += 1;
        else if (sign === "-") deletions += 1;
      }
  }
  return shown ? { additions, deletions } : null;
}
