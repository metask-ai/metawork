import assert from "node:assert/strict";
import { performance } from "node:perf_hooks";
import test from "node:test";

import {
  countLines,
  maxMergedChanges,
  mergeFileChanges,
} from "../frontend/src/features/task-panel/file-change-merge.ts";
import { diffRows } from "../frontend/src/features/task-panel/diff-lines.ts";
import { parseRecordedDiff } from "../frontend/src/features/task-panel/recorded-diff.ts";

const marker = "\\ No newline at end of file";

/** Mulberry32: every step stays inside 32 bits, so no draw loses its bits. */
function randomSource(seed) {
  let state = seed | 0;
  return (below) => {
    state = (state + 0x6d2b79f5) | 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed ^= mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed);
    return Math.floor((((mixed ^ (mixed >>> 14)) >>> 0) / 4294967296) * below);
  };
}

/** The lines of a file; the last carries the marker when no line break ends it. */
function fileLines(content) {
  if (!content) return [];
  const lines = content.split("\n");
  if (lines.at(-1) === "") lines.pop();
  else lines.push(`${lines.pop()}\n`);
  return lines;
}

/** The shortest change by the plain full table, apart from the one under test. */
function compare(before, after) {
  const table = Array.from({ length: before.length + 1 }, () =>
    new Array(after.length + 1).fill(0),
  );
  for (let i = before.length - 1; i >= 0; i -= 1)
    for (let j = after.length - 1; j >= 0; j -= 1)
      table[i][j] =
        before[i] === after[j]
          ? table[i + 1][j + 1] + 1
          : Math.max(table[i + 1][j], table[i][j + 1]);
  const lines = [];
  let i = 0;
  let j = 0;
  while (i < before.length || j < after.length) {
    if (i < before.length && j < after.length && before[i] === after[j]) {
      lines.push([" ", before[i++]]);
      j += 1;
    } else if (
      j >= after.length ||
      (i < before.length && table[i + 1][j] >= table[i][j + 1])
    )
      lines.push(["-", before[i++]]);
    else lines.push(["+", after[j++]]);
  }
  return lines;
}

/** Writes a diff the way AgentCore does: three lines around, exact counts. */
function unifiedDiff(before, after) {
  const lines = compare(before, after);
  const changed = lines.flatMap(([sign], index) =>
    sign === " " ? [] : [index],
  );
  const ranges = [];
  for (const index of changed) {
    const range = ranges.at(-1);
    if (range && index - range.end <= 7) range.end = index;
    else ranges.push({ start: index, end: index });
  }
  const text = ["--- a/file", "+++ b/file"];
  for (const range of ranges) {
    const start = Math.max(0, range.start - 3);
    const body = lines.slice(start, range.end + 4);
    const count = (all, sign) => all.filter((line) => line[0] !== sign).length;
    const olds = count(body, "+");
    const news = count(body, "-");
    const oldStart = count(lines.slice(0, start), "+") + (olds ? 1 : 0);
    const newStart = count(lines.slice(0, start), "-") + (news ? 1 : 0);
    text.push(`@@ -${oldStart},${olds} +${newStart},${news} @@`);
    for (const [sign, line] of body)
      if (line.endsWith("\n")) text.push(sign + line.slice(0, -1), marker);
      else text.push(sign + line);
  }
  return ranges.length ? `${text.join("\n")}\n` : "";
}

let changeNumber = 0;
/** One change as the Host lists it, and the diff it recorded. */
function recorded(kind, before, after, overrides = {}) {
  const content = unifiedDiff(fileLines(before), fileLines(after));
  changeNumber += 1;
  return {
    change: {
      id: `change-${changeNumber}`,
      order: String(changeNumber),
      kind,
      status: "applied",
      displayPath: "file",
      fromDisplayPath: kind === "moved" ? "from" : null,
      beforeBytes: String(Buffer.byteLength(before)),
      afterBytes: String(Buffer.byteLength(after)),
      diffAvailable: content !== "",
      diffComplete: true,
      redacted: false,
      ...overrides,
    },
    diff: content
      ? { status: "ready", content, complete: true, redacted: false }
      : null,
  };
}

/** Lays the hunks over a file; null when a line they name is not there. */
function applyHunks(before, hunks) {
  const after = [];
  let at = 0;
  for (const { oldStart, newStart, lines } of hunks) {
    while (at < oldStart - 1) {
      if (at >= before.length) return null;
      after.push(before[at++]);
    }
    if (after.length !== newStart - 1) return null;
    for (const [sign, text] of lines) {
      if (sign !== "+" && before[at++] !== text) return null;
      if (sign !== "-") after.push(text);
    }
  }
  return [...after, ...before.slice(at)];
}

/** A file's life over one to six changes, with everything recorded. */
function randomHistory(random) {
  // Few different lines on purpose, so that a mistake in position shows.
  const ending = random(4) === 0 ? "\r\n" : "\n";
  const line = () => `line ${random(12)}${random(9) ? ending : "\n"}`;
  const text = (count) => Array.from({ length: count }, line).join("");
  const edit = (content) => {
    const lines = fileLines(content).map((item) =>
      item.endsWith("\n") ? item : `${item}\n`,
    );
    for (let step = 0; step <= random(3); step += 1)
      lines.splice(
        random(lines.length + 1),
        random(4),
        ...Array.from({ length: random(4) }, line),
      );
    const next = lines.join("");
    return random(6) ? next : next.replace(/\n$/, "");
  };
  let current = random(4) ? text(random(60)) : null;
  const before = current;
  const records = [];
  const steps = 1 + random(6);
  while (records.length < steps) {
    const roll = random(12);
    if (current === null) {
      const next = text(random(40));
      records.push(recorded("created", "", next));
      current = next;
    } else if (roll === 0) {
      const removed = recorded("deleted", current, "");
      // Some deletions say how large the file was and nothing else.
      if (records.length && random(2)) {
        removed.diff = null;
        removed.change.diffAvailable = false;
      }
      records.push(removed);
      current = null;
    } else {
      const next = roll === 1 ? current : edit(current);
      const kind = roll <= 2 ? "moved" : "modified";
      if (next === current && kind !== "moved") continue;
      records.push(recorded(kind, current, next));
      current = next;
    }
  }
  return { records, before, after: current };
}

/** Whether the merged changes turn the file before into the file after. */
function judge(merge, { records, before, after }) {
  const parts = merge(records);
  if (parts.length !== 1) return "apart";
  const [part] = parts;
  const olds = fileLines(before ?? "");
  const news = fileLines(after ?? "");
  const lines =
    part.kind === "unchanged"
      ? olds
      : part.kind === "diff"
        ? applyHunks(olds, part.hunks)
        : null;
  if (!lines || lines.join("\n") !== news.join("\n")) return "wrong";
  const shown = countLines(parts);
  const least = compare(olds, news).filter(([sign]) => sign !== " ").length;
  return (shown ? shown.additions + shown.deletions : 0) === least
    ? "shortest"
    : "longer";
}

function tally(merge, histories) {
  const counts = { shortest: 0, longer: 0, wrong: 0, apart: 0 };
  for (const history of histories) counts[judge(merge, history)] += 1;
  return counts;
}

test("joined changes turn the first file into the last, and mistakes show", () => {
  const random = randomSource(20261224);
  const histories = [];
  while (histories.length < 3_000) {
    const history = randomHistory(random);
    // A deletion that recorded nothing says what is gone only when the
    // whole file is known.
    const blind = history.records.some(
      ({ change, diff }, index) =>
        change.kind === "deleted" &&
        !diff &&
        !history.records
          .slice(0, index)
          .some((record) =>
            ["created", "deleted"].includes(record.change.kind),
          ),
    );
    if (!blind) histories.push(history);
  }
  // The generator makes the cases it is there for.
  const made = (kind) =>
    histories.filter(({ records }) =>
      records.some(({ change }) => change.kind === kind),
    ).length;
  for (const kind of ["created", "modified", "deleted", "moved"])
    assert.ok(made(kind) > 300, `${kind}: ${made(kind)}`);
  assert.ok(histories.filter(({ records }) => records.length > 3).length > 900);

  const counts = tally(mergeFileChanges, histories);
  assert.deepEqual(
    { wrong: counts.wrong, apart: counts.apart },
    {
      wrong: 0,
      apart: 0,
    },
  );
  assert.ok(counts.shortest > 2_900, `${counts.shortest} are the shortest`);

  // The same check on merges that are wrong in one place each.
  const moveHunks = (parts, by) =>
    parts.map((part) =>
      part.kind === "diff"
        ? {
            ...part,
            hunks: part.hunks.map((hunk) => ({
              ...hunk,
              oldStart: hunk.oldStart + by,
              newStart: hunk.newStart + by,
            })),
          }
        : part,
    );
  const broken = {
    "a change is left out": (records) =>
      mergeFileChanges(records.filter((_, index) => index !== 1)),
    "every place is one line off": (records) =>
      moveHunks(mergeFileChanges(records), 1),
    "only the last change is shown": (records) =>
      mergeFileChanges(records.slice(-1)),
    "a removed line is dropped": (records) =>
      mergeFileChanges(records).map((part) =>
        part.kind === "diff"
          ? {
              ...part,
              hunks: part.hunks.map((hunk) => {
                const at = hunk.lines.findIndex(([sign]) => sign === "-");
                return {
                  ...hunk,
                  lines: hunk.lines.toSpliced(at, at < 0 ? 0 : 1),
                };
              }),
            }
          : part,
      ),
  };
  for (const [name, merge] of Object.entries(broken)) {
    const { wrong, apart } = tally(merge, histories);
    assert.ok(wrong + apart > 1_000, `${name}: found ${wrong + apart}`);
  }
});

test("a change nobody recorded splits what is shown", () => {
  const random = randomSource(7);
  let split = 0;
  let missed = 0;
  while (split + missed < 1_000) {
    const line = () => `line ${random(12)}\n`;
    const edit = (content) => {
      const lines = content.match(/.*\n/g) ?? [];
      lines.splice(random(lines.length + 1), random(4), line(), line());
      return lines.join("");
    };
    const first = Array.from({ length: 10 + random(50) }, line).join("");
    const second = edit(first);
    const between = edit(second);
    if (between === second || second === first) continue;
    const last = edit(between);
    if (last === between) continue;
    const parts = mergeFileChanges([
      recorded("modified", first, second),
      recorded("modified", between, last),
    ]);
    if (parts.length === 1) missed += 1;
    else {
      split += 1;
      assert.deepEqual(
        parts.map(({ after }) => after),
        [null, "other_change"],
      );
    }
  }
  assert.ok(split >= 850, `split ${split} of ${split + missed}`);
});

test("a line that is not the one left there splits what is shown, at any size", () => {
  const left = "one\nTWO\nthree\n";
  const found = "one\nTwo\nthree\n";
  assert.equal(left.length, found.length);
  const parts = mergeFileChanges([
    recorded("modified", "one\ntwo\nthree\n", left),
    recorded("modified", found, "one\nTwo\n3\n"),
  ]);
  assert.deepEqual(
    parts.map(({ after }) => after),
    [null, "other_change"],
  );
});

const only = (parts) => {
  assert.equal(parts.length, 1);
  return parts[0];
};
const shown = (part) =>
  part.hunks.flatMap(({ lines }) => lines.map(([sign, text]) => sign + text));

test("a step that is undone later is not shown", () => {
  const a = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\n";
  const b = a.replace("five", "FIVE");
  const c = b.replace("two\n", "");
  const undone = [
    recorded("modified", a, b),
    recorded("modified", b, c),
    recorded("modified", c, a.replace("two\n", "")),
  ];
  const part = only(mergeFileChanges(undone));
  assert.deepEqual(shown(part), [" one", "-two", " three", " four", " five"]);
  assert.deepEqual(countLines([part]), { additions: 0, deletions: 1 });
  assert.equal(
    only(
      mergeFileChanges([
        recorded("modified", a, b),
        recorded("modified", b, a),
      ]),
    ).kind,
    "unchanged",
  );
});

test("a created file shows what it came to, and nothing once it is gone", () => {
  const created = recorded("created", "", "one\ntwo\n");
  const edited = recorded("modified", "one\ntwo\n", "one\n2\nthree\n");
  assert.deepEqual(shown(only(mergeFileChanges([created, edited]))), [
    "+one",
    "+2",
    "+three",
  ]);
  const gone = recorded("deleted", "one\n2\nthree\n", "");
  gone.diff = null;
  assert.equal(
    only(mergeFileChanges([created, edited, gone])).kind,
    "unchanged",
  );
  // An empty file has no lines to record.
  assert.equal(
    only(mergeFileChanges([recorded("created", "", "")])).kind,
    "unchanged",
  );
});

test("a deleted file that is made again is compared with what it was", () => {
  const before = "one\ntwo\nthree\n";
  const parts = mergeFileChanges([
    recorded("deleted", before, ""),
    recorded("created", "", "one\n2\nthree\n"),
  ]);
  assert.deepEqual(shown(only(parts)), [" one", "-two", "+2", " three"]);
  // Nobody recorded what was deleted: the two stand on their own.
  const unknown = recorded("deleted", before, "");
  unknown.diff = null;
  assert.deepEqual(
    mergeFileChanges([unknown, recorded("created", "", "one\n")]).map(
      ({ kind, after }) => [kind, after],
    ),
    [
      ["unavailable", null],
      ["diff", "next_change"],
    ],
  );
});

test("a file that moved keeps its changes on both sides of the move", () => {
  const a = "one\ntwo\nthree\n";
  const b = "one\n2\nthree\n";
  const moved = recorded("moved", b, b);
  assert.equal(moved.diff, null);
  assert.equal(only(mergeFileChanges([moved])).kind, "unchanged");
  const parts = mergeFileChanges([
    recorded("modified", a, b),
    moved,
    recorded("modified", b, "one\n2\n3\n"),
  ]);
  assert.deepEqual(shown(only(parts)), [" one", "-two", "-three", "+2", "+3"]);
});

test("line endings and a missing last line break are changes of their own", () => {
  const crlf = recorded("modified", "one\r\ntwo\r\n", "one\ntwo\r\n");
  const part = only(mergeFileChanges([crlf]));
  assert.deepEqual(shown(part), ["-one\r", "+one", " two\r"]);
  assert.deepEqual(
    diffRows(part.hunks).map(({ text, ending }) => [text, ending]),
    [
      ["one", "crlf"],
      ["one", "lf"],
      ["two", null],
    ],
  );
  const ended = [
    recorded("modified", "one\ntwo", "one\ntwo\n"),
    recorded("modified", "one\ntwo\n", "one\ntwo\nthree"),
  ];
  assert.ok(ended[0].diff.content.includes(marker));
  assert.deepEqual(shown(only(mergeFileChanges(ended))), [
    " one",
    "-two\n",
    "+two",
    "+three\n",
  ]);
  assert.equal(
    only(
      mergeFileChanges([
        ended[0],
        recorded("modified", "one\ntwo\n", "one\ntwo"),
      ]),
    ).kind,
    "unchanged",
  );
});

test("a change that is hidden, cut or half applied is shown on its own", () => {
  const texts = ["a\nb\nc\n", "a\nB\nc\n", "a\nB\nC\n", "A\nB\nC\n"];
  const steps = () =>
    texts
      .slice(1)
      .map((next, index) => recorded("modified", texts[index], next));
  for (const spoil of [
    ({ diff }) => (diff.redacted = true),
    ({ diff }) => (diff.complete = false),
    ({ change }) => (change.diffComplete = false),
    ({ change }) => (change.status = "partial"),
    ({ change }) => (change.redacted = true),
  ]) {
    const records = steps();
    spoil(records[1]);
    const parts = mergeFileChanges(records);
    assert.deepEqual(
      parts.map(({ kind, after }) => [kind, after]),
      [
        ["diff", null],
        ["diff", "next_change"],
        ["diff", "next_change"],
      ],
    );
  }
  const records = steps();
  records[1].diff = {
    status: "unavailable",
    reason: "missing",
    content: "",
  };
  const parts = mergeFileChanges(records);
  assert.equal(parts[1].kind, "unavailable");
  assert.equal(parts[1].reason, "missing");
  assert.equal(parts[1].change.id, records[1].change.id);
});

test("very many or very large changes are shown one after another", () => {
  const texts = Array.from(
    { length: maxMergedChanges + 2 },
    (_, index) => `line ${index}\n`,
  );
  const records = texts
    .slice(1)
    .map((next, index) => recorded("modified", texts[index], next));
  assert.equal(mergeFileChanges(records.slice(0, -1)).length, 1);
  assert.equal(mergeFileChanges(records).length, records.length);
  assert.ok(
    mergeFileChanges(records)
      .slice(1)
      .every(({ after }) => after === "next_change"),
  );
  const wide = Array.from(
    { length: 10 },
    (_, index) => `${String(index).repeat(130_000)}\n`,
  );
  const large = wide
    .slice(1)
    .map((next, index) => recorded("modified", wide[index], next));
  assert.equal(mergeFileChanges(large.slice(0, 7)).length, 1);
  assert.equal(mergeFileChanges(large).length, large.length);
});

test("diffs an earlier AgentCore recorded read the same", () => {
  // One line too many in the header, and the lines between two near changes
  // in both hunks.
  const { hunks } = parseRecordedDiff(
    [
      "--- a/file",
      "+++ b/file",
      "@@ -1,7 +1,7 @@",
      " l1",
      "-l2",
      "+L2",
      " l3",
      " l4",
      " l5",
      "@@ -4,6 +4,6 @@",
      " l4",
      " l5",
      " l6",
      "-l7",
      "+L7",
      " l8",
      " l9",
    ].join("\n"),
  );
  assert.equal(hunks, null, "two lines too many are not a known mistake");
  const known = parseRecordedDiff(
    [
      "@@ -1,6 +1,6 @@",
      " l1",
      "-l2",
      "+L2",
      " l3",
      " l4",
      " l5",
      "@@ -4,6 +4,6 @@",
      " l4",
      " l5",
      " l6",
      "-l7",
      "+L7",
      " l8",
      " l9",
    ].join("\n"),
  );
  assert.deepEqual(
    known.hunks.map(({ oldStart, newStart, lines }) => [
      oldStart,
      newStart,
      lines.length,
    ]),
    [
      [1, 1, 6],
      [6, 6, 5],
    ],
  );
  assert.equal(
    parseRecordedDiff("@@ -1,0 +1,2 @@\n+a\n+b\n").hunks[0].oldStart,
    1,
  );
});

test("lines whose places do not add up are kept as they are", () => {
  for (const content of [
    "@@ -1,2 +1,2 @@\n-old\n+new\n",
    "@@ -1 +1 @@\nold\n",
    "@@ -999999999999999999999 +1 @@\n-old\n+new\n",
    "Binary files a and b differ\n",
  ]) {
    const { hunks, lines } = parseRecordedDiff(content);
    assert.equal(hunks, null);
    assert.deepEqual(lines, content.trimEnd().split("\n"));
    const record = recorded("modified", "a\n", "b\n");
    record.diff.content = content;
    assert.equal(only(mergeFileChanges([record])).kind, "raw");
  }
});

test("large files are joined without holding up the interface", () => {
  const rows = Array.from({ length: 5_000 }, (_, index) => `row ${index}`);
  const random = randomSource(3);
  const records = [];
  let current = rows;
  for (let step = 0; step < 60; step += 1) {
    const at = 3 + random(current.length - 8);
    const next = current.toSpliced(at, 1, `edit ${step}`, `more ${step}`);
    const content = [
      `@@ -${at - 2},7 +${at - 2},8 @@`,
      ...current.slice(at - 3, at).map((text) => ` ${text}`),
      `-${current[at]}`,
      `+edit ${step}`,
      `+more ${step}`,
      ...current.slice(at + 1, at + 4).map((text) => ` ${text}`),
      "",
    ].join("\n");
    const record = recorded("modified", "a\n", "b\n");
    const bytes = (lines) => String(lines.join("\n").length + 1);
    Object.assign(record.change, {
      beforeBytes: bytes(current),
      afterBytes: bytes(next),
    });
    record.diff.content = content;
    records.push(record);
    current = next;
  }
  let started = performance.now();
  const part = only(mergeFileChanges(records));
  const joined = performance.now() - started;
  assert.deepEqual(applyHunks(rows, part.hunks), current);
  assert.ok(joined < 500, `60 changes took ${joined.toFixed(1)} ms`);

  // A file written anew twice is too much for one table. It stays right.
  const written = (name) =>
    Array.from({ length: 4_000 }, (_, index) =>
      index % 5 ? `${name} ${index}` : `row ${index}`,
    );
  const whole = (before, after) => {
    const record = recorded("modified", "a\n", "b\n");
    record.change.beforeBytes = String(before.length);
    record.change.afterBytes = String(after.length);
    record.diff.content = [
      `@@ -1,${before.length} +1,${after.length} @@`,
      ...before.map((text) => `-${text}`),
      ...after.map((text) => `+${text}`),
      "",
    ].join("\n");
    return record;
  };
  const [first, second, third] = ["a", "b", "c"].map(written);
  started = performance.now();
  const rewritten = only(
    mergeFileChanges([whole(first, second), whole(second, third)]),
  );
  const took = performance.now() - started;
  assert.deepEqual(applyHunks(first, rewritten.hunks), third);
  assert.ok(took < 500, `a rewritten file took ${took.toFixed(1)} ms`);
});
