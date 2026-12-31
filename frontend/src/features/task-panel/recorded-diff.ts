/**
 * One line of a recorded diff. The text is the file's own, so a CRLF file
 * keeps its `\r`; `noNewline` ends the text of a last line that has no line
 * break, which no other line can contain.
 */
export type DiffLine = readonly [sign: " " | "-" | "+", text: string];

/** Where a stretch of lines stands, and its lines. Both starts are 1-based. */
export type DiffHunk = {
  oldStart: number;
  newStart: number;
  lines: DiffLine[];
};

export const noNewline = "\n";

/**
 * A recorded diff. `hunks` is null when its lines do not add up to what its
 * headers say: the lines are still there to be read, without their places.
 */
export type RecordedDiff = { hunks: DiffHunk[] | null; lines: string[] };

const hunkHeader = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/;

/**
 * The first line of one side. A side of no lines is the whole of an empty
 * file, whose header says 0 or 1; anything else names the line before it.
 */
function sideStart(start: number, count: number): number {
  return count > 0 ? start : start <= 1 ? 1 : start + 1;
}

function parseHunk(
  header: RegExpExecArray,
  body: readonly string[],
): DiffHunk | null {
  const oldCount = header[2] === undefined ? 1 : Number(header[2]);
  const newCount = header[4] === undefined ? 1 : Number(header[4]);
  const oldStart = sideStart(Number(header[1]), oldCount);
  const newStart = sideStart(Number(header[3]), newCount);
  if (
    ![oldStart, newStart, oldCount, newCount].every(Number.isSafeInteger) ||
    oldStart < 1 ||
    newStart < 1
  )
    return null;
  const lines: DiffLine[] = [];
  let olds = 0;
  let news = 0;
  for (const line of body) {
    const sign = line[0];
    if (sign === "\\") {
      const last = lines.at(-1);
      if (!last || last[1].endsWith(noNewline)) return null;
      lines[lines.length - 1] = [last[0], last[1] + noNewline];
      continue;
    }
    if (sign !== " " && sign !== "-" && sign !== "+") return null;
    if (sign !== "+") olds += 1;
    if (sign !== "-") news += 1;
    lines.push([sign, line.slice(1)]);
  }
  // Earlier AgentCore versions counted one unchanged line too many on both
  // sides when more of them followed the hunk.
  const extra = lines.at(-1)?.[0] === " " ? 1 : 0;
  const exact = olds === oldCount && news === newCount;
  const over = extra && olds + 1 === oldCount && news + 1 === newCount;
  return exact || over ? { oldStart, newStart, lines } : null;
}

/** Appends a hunk, without the unchanged lines the one before it ends in. */
function appendHunk(hunks: DiffHunk[], next: DiffHunk): boolean {
  const previous = hunks.at(-1);
  if (!previous) {
    hunks.push(next);
    return true;
  }
  const oldEnd =
    previous.oldStart + previous.lines.filter(([sign]) => sign !== "+").length;
  const newEnd =
    previous.newStart + previous.lines.filter(([sign]) => sign !== "-").length;
  // The same versions repeated them when two changes were a few lines apart.
  const repeated = Math.max(0, oldEnd - next.oldStart);
  const lines = next.lines.slice(repeated);
  if (
    next.lines.slice(0, repeated).some(([sign]) => sign !== " ") ||
    next.newStart - newEnd !== next.oldStart - oldEnd
  )
    return false;
  if (lines.length)
    hunks.push({
      oldStart: next.oldStart + repeated,
      newStart: next.newStart + repeated,
      lines,
    });
  return true;
}

/** Reads the unified diff the Host recorded for one change of one file. */
export function parseRecordedDiff(content: string): RecordedDiff {
  const all = content.split("\n");
  if (all.at(-1) === "") all.pop();
  const first = all.findIndex((line) => line.startsWith("@@ "));
  // What comes before the first hunk names the file, which its header does.
  const lines =
    first < 0
      ? all.filter((line) => !/^(?:---|\+\+\+) /.test(line))
      : all.slice(first);
  if (first < 0) return { hunks: lines.length ? null : [], lines };
  const hunks: DiffHunk[] = [];
  for (let index = 0; index < lines.length;) {
    const header = hunkHeader.exec(lines[index]!);
    let end = index + 1;
    while (end < lines.length && !lines[end]!.startsWith("@@ ")) end += 1;
    const hunk = header && parseHunk(header, lines.slice(index + 1, end));
    if (!hunk || !appendHunk(hunks, hunk)) return { hunks: null, lines };
    index = end;
  }
  return { hunks, lines };
}
